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

  test "carries the API's longest text" do
    assert DetoxifySh.max_text_length() == @suite["maxTextLength"]
    assert DetoxifySh.max_text_lengths() == @suite["maxTextLengths"]
  end

  for entry <- @suite["cases"] do
    # This client is for servers and does not sign device proofs.
    if "deviceProof" in (entry["requires"] || []) do
      @tag skip: "needs device proofs, which this client does not sign"
    end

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

    fetches = :counters.new(1, [])
    keys = options["publishableKeys"]

    publishable_key =
      if keys do
        # Its keys in order, the last repeating, counting each call.
        fn ->
          :counters.add(fetches, 1, 1)
          Enum.at(keys, min(:counters.get(fetches, 1), length(keys)) - 1)
        end
      else
        options["publishableKey"]
      end

    expect = entry["expect"]
    text = text_of(entry)
    call = if entry["call"]["model"], do: [model: entry["call"]["model"]], else: []

    # Making the client is part of the case: a setup the client refuses is its outcome.
    outcome =
      try do
        client =
          DetoxifySh.new(
            [
              base_url: base_url,
              # Every case gets a client of its own; with the application's shared cache it
              # would still see the results of earlier cases with the same text.
              cache: false,
              sleep: fn milliseconds -> send(test, {:slept, milliseconds / 1000}) end
            ] ++
              if(options["mode"], do: [mode: String.to_existing_atom(options["mode"])], else: []) ++
              if(Map.has_key?(options, "apiKey"), do: [api_key: options["apiKey"]], else: []) ++
              if(publishable_key, do: [publishable_key: publishable_key], else: []) ++
              if(options["maxRetries"], do: [max_retries: options["maxRetries"]], else: []) ++
              if(options["timeoutMs"], do: [timeout: options["timeoutMs"]], else: []) ++
              if(options["model"], do: [model: options["model"]], else: []) ++
              if(Map.has_key?(options, "splitLongTexts"),
                do: [split_long_texts: options["splitLongTexts"]],
                else: []
              )
          )

        for secret <- secrets(entry), do: refute(inspect(client) =~ secret)

        case entry["method"] do
          "createPublishableKey" ->
            DetoxifySh.create_publishable_key(client, params(entry["params"]))

          "analyzeSegments" ->
            DetoxifySh.analyze_segments(client, text, call)

          "submit" ->
            DetoxifySh.submit(client, text, entry["environment"], call)

          "submitLarge" ->
            DetoxifySh.submit_large(client, text, entry["environment"], call)

          "getResult" ->
            DetoxifySh.get_result(client, entry["id"])

          "waitForResult" ->
            wait = entry["waitTimeoutMs"]

            DetoxifySh.wait_for_result(
              client,
              entry["id"],
              if(wait, do: [timeout: wait], else: [])
            )

          _ ->
            DetoxifySh.analyze(client, text, call)
        end
      rescue
        error in DetoxifySh.Error -> {:error, error}
      end

    # Each part of the outcome is reduced to what the case states, then compared whole.
    case expect["error"] do
      nil ->
        assert {:ok, result} = outcome

        case entry["method"] do
          "createPublishableKey" ->
            assert as_json(result) == expect["publishableKey"]
            refute inspect(result) =~ result.key

          "analyzeSegments" ->
            assert Enum.map(result, &as_json/1) == expect["results"]

          "submit" ->
            assert as_json(result) == expect["submission"]

          "submitLarge" ->
            assert Enum.map(result, &as_json/1) == expect["submissions"]

          method when method in ["getResult", "waitForResult"] ->
            assert as_json(result) == expect["asyncResult"]

          _ ->
            assert as_json(result) == expect["result"]
        end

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
            Enum.any?(secrets(entry), fn secret ->
              String.contains?(Exception.message(error), secret) or
                String.contains?(inspect(error), secret)
            end)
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

    if expect["keyFetches"], do: assert(:counters.get(fetches, 1) == expect["keyFetches"])

    if expect["authorizations"] do
      assert Enum.map(requests, & &1["headers"]["authorization"]) == expect["authorizations"]
    end

    # No device key is ever given to this client, so nothing may be signed.
    assert Enum.filter(requests, &Map.has_key?(&1["headers"], "dpop")) == []

    case entry["method"] do
      "createPublishableKey" -> check_mint(requests, expect)
      method when method in ["getResult", "waitForResult"] -> check_fetch(requests, entry)
      _ -> check_analyze(requests, entry, text)
    end
  end

  defp shape(request) do
    %{
      method: request["method"],
      path: request["path"],
      json: String.starts_with?(request["headers"]["content-type"] || "", "application/json"),
      user_agent: Regex.match?(@user_agent, request["headers"]["user-agent"] || "")
    }
  end

  defp check_mint(requests, expect) do
    for request <- requests do
      assert shape(request) ==
               %{method: "POST", path: "/v1/publishable-keys", json: true, user_agent: true}

      assert Jason.decode!(request["body"]) == (get_in(expect, ["request", "body"]) || %{})
    end
  end

  # A GET for the id as one segment of the path, with the key, and nothing in a body.
  defp check_fetch(requests, entry) do
    path = get_in(entry, ["expect", "request", "path"]) || "/v1/results/#{entry["id"]}"

    for request <- requests do
      assert request |> shape() |> Map.put(:body, request["body"]) ==
               %{method: "GET", path: path, json: false, user_agent: true, body: ""}
    end
  end

  defp check_analyze(requests, entry, text) do
    expect = entry["expect"]
    bodies = for request <- requests, do: Jason.decode!(request["body"])
    sent = for body <- bodies, do: body["text"]
    # An environment is sent by submit, the one the call named, and by nothing else.
    environment = if entry["method"] in ["submit", "submitLarge"], do: entry["environment"]

    case expect["request"] do
      %{"body" => body} -> assert hd(bodies) == body
      _ -> :ok
    end

    # The model in force: the call's, else the client's, else none, and then none is sent.
    model = entry["call"]["model"] || entry["client"]["model"]

    assert Enum.map(bodies, & &1["model"]) ==
             (expect["models"] || Enum.map(requests, fn _ -> model end))

    for {request, body} <- Enum.zip(requests, bodies) do
      expected = %{"text" => if(expect["segments"], do: body["text"], else: text)}
      expected = if model, do: Map.put(expected, "model", model), else: expected

      assert Map.put(shape(request), :body, body) == %{
               method: "POST",
               path: "/v1/analyze",
               json: true,
               user_agent: true,
               body:
                 if(environment,
                   do: Map.put(expected, "environment", environment),
                   else: expected
                 )
             }
    end

    if expect["segments"] do
      assert Enum.map(sent, &utf16_length/1) == expect["segments"]
      assert String.starts_with?(text, Enum.join(sent))
    end
  end

  # A case's text: its `text`, then each of its `repeat` runs.
  defp text_of(entry) do
    runs = for run <- entry["repeat"] || [], do: String.duplicate(run["unit"], run["times"])
    IO.iodata_to_binary([entry["text"] || "" | runs])
  end

  # Every key the case uses: none may show in the client's or an error's printed form.
  defp secrets(entry) do
    options = entry["client"]

    [@api_key, options["publishableKey"] | options["publishableKeys"] || []]
    |> Enum.filter(&is_binary/1)
  end

  # A case's params, under this client's names for them.
  defp params(params) do
    names = %{
      "expiresIn" => :expires_in,
      "allowedOrigins" => :allowed_origins,
      "deviceKey" => :device_key,
      "maxUnits" => :max_units,
      "label" => :label
    }

    for {name, value} <- params || %{}, do: {Map.fetch!(names, name), value}
  end

  # Counted apart from the client's own counting, by encoding: two bytes a code unit.
  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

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

  # A score the model did not return is nil in the struct, and absent from the case.
  defp as_json(%DetoxifySh.Result{model: model, scores: scores}) do
    present =
      for {field, score} <- Map.from_struct(scores), score != nil, into: %{}, do: {field, score}

    %{"model" => model, "scores" => as_json(present)}
  end

  defp as_json(%DetoxifySh.Submission{} = submission) do
    %{
      "id" => submission.id,
      "status" => submission.status,
      "environment" => submission.environment
    }
  end

  # Only what its status has: a result when completed, an error when failed.
  defp as_json(%DetoxifySh.AsyncResult{id: id, status: status, result: result, error: error}) do
    %{"id" => id, "status" => Atom.to_string(status)}
    |> Map.merge(if(result, do: %{"result" => as_json(result)}, else: %{}))
    |> Map.merge(if(error, do: %{"error" => as_json(error)}, else: %{}))
  end

  defp as_json(%DetoxifySh.PublishableKey{} = key) do
    %{
      "id" => key.id,
      "key" => key.key,
      "expiresAt" => key.expires_at,
      "allowedOrigins" => key.allowed_origins,
      "deviceKey" => key.device_key,
      "maxUnits" => key.max_units,
      "label" => key.label
    }
  end

  defp as_json(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end
