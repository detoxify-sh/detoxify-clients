defmodule DetoxifySh.ConformanceTest do
  # Plays every case in conformance/cases.json against this client. The rules for a
  # runner are at the top of that file. Not async: cases set DETOXIFY_API_KEY.
  use ExUnit.Case, async: false

  @moduletag :conformance

  @path Path.expand("../../conformance/cases.json", __DIR__)
  @external_resource @path
  @suite Jason.decode!(File.read!(@path))

  @api_key @suite["apiKey"]
  @user_agent Regex.compile!(@suite["userAgent"])

  setup_all do
    server = System.fetch_env!("DETOXIFY_CONFORMANCE_URL") |> String.trim_trailing("/")
    saved = System.get_env("DETOXIFY_API_KEY")

    on_exit(fn ->
      if saved,
        do: System.put_env("DETOXIFY_API_KEY", saved),
        else: System.delete_env("DETOXIFY_API_KEY")
    end)

    %{server: server}
  end

  for entry <- @suite["cases"] do
    @tag case: entry
    test entry["name"], %{server: server, case: entry} do
      play(server, entry)
    end
  end

  defp play(server, entry) do
    name = entry["name"]
    Req.delete!("#{server}/_requests/#{name}", retry: false)

    case entry["env"] do
      %{"DETOXIFY_API_KEY" => key} -> System.put_env("DETOXIFY_API_KEY", key)
      _ -> System.delete_env("DETOXIFY_API_KEY")
    end

    options = entry["client"]
    test = self()

    base_url =
      if entry["connect"] == "refused",
        do: "http://127.0.0.1:#{closed_port()}",
        else: "#{server}/case/#{name}"

    client =
      DetoxifySh.new(
        [
          base_url: base_url,
          # Every case gets a client of its own; with the application's shared cache it would
          # still see the results of earlier cases with the same text.
          cache: false,
          sleep: fn milliseconds -> send(test, {:slept, milliseconds / 1000}) end
        ] ++
          if(Map.has_key?(options, "apiKey"), do: [api_key: options["apiKey"]], else: []) ++
          if(options["maxRetries"], do: [max_retries: options["maxRetries"]], else: []) ++
          if(options["timeoutMs"], do: [timeout: options["timeoutMs"]], else: [])
      )

    refute inspect(client) =~ @api_key

    expect = entry["expect"]
    outcome = DetoxifySh.analyze(client, entry["text"])

    # Each part of the outcome is reduced to what the case states, then compared whole.
    case expect["error"] do
      nil ->
        assert {:ok, result} = outcome
        assert as_json(result) == expect["result"]

      expected ->
        assert {:error, error} = outcome

        actual = %{
          "class" => error.__struct__,
          "code" => error.code,
          "status" => error.status,
          "helpUrl" => error.help_url,
          "details" => error.details && Enum.map(error.details, &as_json/1),
          "retryAfter" => error.retry_after,
          "leaksKey" =>
            String.contains?(Exception.message(error), @api_key) or
              String.contains?(inspect(error), @api_key)
        }

        actual =
          if Map.has_key?(expected, "message"),
            do: Map.put(actual, "message", error.message),
            else: actual

        assert actual ==
                 expected
                 |> Map.put("class", module_for(expected["class"]))
                 |> Map.put("leaksKey", false)
    end

    planned = expect["delays"] || []

    delays =
      slept()
      |> Enum.with_index()
      |> Enum.map(fn {seconds, retry} ->
        if Enum.at(planned, retry) == "backoff" and seconds >= 0.25 * 2 ** retry and
             seconds <= 0.75 * 2 ** retry,
           do: "backoff",
           else: seconds
      end)

    assert delays == planned

    requests = Req.get!("#{server}/_requests/#{name}", retry: false).body
    authorization = get_in(requests, [Access.at(0), "headers", "authorization"])

    if expect["attempts"] != nil, do: assert(length(requests) == expect["attempts"])

    case expect["request"] do
      %{"authorization" => expected} -> assert authorization == expected
      _ -> :ok
    end

    for request <- requests do
      assert %{
               method: request["method"],
               path: request["path"],
               json:
                 String.starts_with?(request["headers"]["content-type"] || "", "application/json"),
               user_agent: Regex.match?(@user_agent, request["headers"]["user-agent"] || ""),
               body: Jason.decode!(request["body"])
             } == %{
               method: "POST",
               path: "/v1/analyze",
               json: true,
               user_agent: true,
               body: %{"text" => entry["text"]}
             }
    end
  end

  # "DetoxifyError", the base class in cases.json, is DetoxifySh.Error here; the rest keep
  # their names under DetoxifySh.
  defp module_for("DetoxifyError"), do: DetoxifySh.Error
  defp module_for(class), do: Module.concat(DetoxifySh, class)

  defp slept do
    receive do
      {:slept, seconds} -> [seconds | slept()]
    after
      0 -> []
    end
  end

  defp as_json(%DetoxifySh.Result{model: model, scores: scores}),
    do: %{"model" => model, "scores" => as_json(Map.from_struct(scores))}

  defp as_json(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end
