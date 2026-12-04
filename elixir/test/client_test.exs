defmodule DetoxifySh.ClientTest do
  # Not async: these change the environment, the application's configuration and the default
  # cache.
  use ExUnit.Case, async: false

  @key "dtx_unit_0123456789abcdef"

  @scores %{
    "toxicity" => 0.5,
    "severe_toxicity" => 0.1,
    "obscene" => 0.2,
    "threat" => 0,
    "insult" => 0.3,
    "identity_attack" => 0.4
  }

  setup do
    saved = System.get_env("DETOXIFY_API_KEY")
    System.delete_env("DETOXIFY_API_KEY")
    DetoxifySh.Cache.clear(DetoxifySh.Cache)

    on_exit(fn ->
      if saved, do: System.put_env("DETOXIFY_API_KEY", saved)

      for key <- [:api_key, :base_url, :timeout, :max_retries, :split_long_texts],
          do: Application.delete_env(:detoxify_sh, key)
    end)
  end

  # Answers every request from the list of {status, headers, body} given to client/2, the last
  # repeating, and tells the test about each request. Req calls its adapter in the calling
  # process, so the list lives in the process dictionary.
  defmodule FakeApi do
    def run(request) do
      [response | rest] = Process.get(FakeApi)
      if rest != [], do: Process.put(FakeApi, rest)
      send(self(), {:request, request})
      {status, headers, body} = response

      response =
        Enum.reduce(headers, Req.Response.new(status: status, body: body), fn {name, value},
                                                                              acc ->
          Req.Response.put_header(acc, name, value)
        end)

      {request, response}
    end
  end

  defp ok, do: {200, [], Jason.encode!(%{model: "original", scores: @scores})}

  defp error(status, code, extra \\ %{}) do
    {status, [], Jason.encode!(%{error: Map.merge(%{code: code, message: "Message."}, extra)})}
  end

  defp client(responses, options \\ []) do
    Process.put(FakeApi, responses)

    DetoxifySh.new(
      [
        api_key: @key,
        req_options: [adapter: FakeApi],
        sleep: fn _ -> :ok end
      ]
      |> Keyword.merge(options)
    )
  end

  defp requests do
    receive do
      {:request, request} -> [request | requests()]
    after
      0 -> []
    end
  end

  describe "options" do
    test "defaults" do
      client = DetoxifySh.new()
      assert client.base_url == "https://api.detoxify.sh"
      assert client.timeout == 30_000
      assert client.max_retries == 2
      assert client.cache == DetoxifySh.Cache
      assert client.split_long_texts == true
      assert client.api_key == nil
    end

    test "the key: given, then configured, then from the environment" do
      System.put_env("DETOXIFY_API_KEY", "dtx_env")
      assert DetoxifySh.new().api_key == "dtx_env"

      Application.put_env(:detoxify_sh, :api_key, "dtx_config")
      assert DetoxifySh.new().api_key == "dtx_config"

      assert DetoxifySh.new(api_key: "dtx_given").api_key == "dtx_given"
    end

    test "an api_key of nil means no key, whatever the environment says" do
      System.put_env("DETOXIFY_API_KEY", "dtx_env")
      assert DetoxifySh.new(api_key: nil).api_key == nil
      assert DetoxifySh.new(api_key: "").api_key == nil
    end

    test "other settings come from configuration when not given" do
      Application.put_env(:detoxify_sh, :base_url, "https://api.example.test/")
      Application.put_env(:detoxify_sh, :max_retries, 5)
      client = DetoxifySh.new(max_retries: 1)
      assert client.base_url == "https://api.example.test"
      assert client.max_retries == 1
    end

    test "cache: false and nil turn the cache off; a name chooses one" do
      assert DetoxifySh.new(cache: false).cache == nil
      assert DetoxifySh.new(cache: nil).cache == nil
      assert DetoxifySh.new(cache: MyApp.Cache).cache == MyApp.Cache
    end

    test "refuses bad options" do
      assert_raise ArgumentError, fn -> DetoxifySh.new(api_key: 42) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(timeout: 0) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(max_retries: -1) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(cache: [max_size: 10]) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(split_long_texts: nil) end
    end

    test "the client's inspected form leaves out the key" do
      refute inspect(DetoxifySh.new(api_key: @key)) =~ @key
    end
  end

  describe "analyze" do
    test "returns the result as structs, with every score a float" do
      assert {:ok, %DetoxifySh.Result{model: "original", scores: scores}} =
               DetoxifySh.analyze(client([ok()]), "hello")

      assert %DetoxifySh.Scores{toxicity: 0.5, threat: +0.0} = scores
      assert is_float(scores.threat)

      [request] = requests()
      assert request.method == :post
      assert URI.to_string(request.url) == "https://api.detoxify.sh/v1/analyze"
      assert Req.Request.get_header(request, "authorization") == ["Bearer " <> @key]

      assert [agent] = Req.Request.get_header(request, "user-agent")
      assert agent =~ ~r/^detoxify-sh-elixir\/\d+\.\d+\.\d+ \(elixir\/[^;]+; otp\/\d+\)$/
    end

    test "sends no authorization without a key" do
      DetoxifySh.analyze(client([ok()], api_key: nil), "hello")
      [request] = requests()
      assert Req.Request.get_header(request, "authorization") == []
    end

    test "analyze! returns the result or raises the error, which does not show the key" do
      assert %DetoxifySh.Result{} = DetoxifySh.analyze!(client([ok()]), "hello")

      error =
        assert_raise DetoxifySh.QuotaExceededError, fn ->
          DetoxifySh.analyze!(
            client([error(429, "quota_exceeded", %{help_url: "https://example.test/plan/"})]),
            "not cached"
          )
        end

      assert error.help_url == "https://example.test/plan/"
      refute Exception.message(error) =~ @key
      refute inspect(error) =~ @key
    end

    test "reads a Retry-After given as an HTTP date" do
      at =
        DateTime.utc_now()
        |> DateTime.add(120)
        |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      {:error, error} =
        DetoxifySh.analyze(
          client([{429, [{"retry-after", at}], elem(error(429, "rate_limited"), 2)}],
            max_retries: 0
          ),
          "hello"
        )

      assert %DetoxifySh.RateLimitError{} = error
      assert error.retry_after in 118..120
    end

    test "refuses text that is not a string" do
      assert_raise ArgumentError, fn -> DetoxifySh.analyze(client([ok()]), :hello) end
      assert_raise ArgumentError, fn -> DetoxifySh.analyze(client([ok()]), <<255>>) end
      assert_raise ArgumentError, fn -> DetoxifySh.analyze_segments(client([ok()]), :hello) end
    end
  end

  describe "a long text" do
    @long String.duplicate("First part. ", 1_500) <> String.duplicate("Second part. ", 1_000)

    defp scores(toxicity, insult) do
      %DetoxifySh.Scores{
        toxicity: toxicity,
        severe_toxicity: 0.1,
        obscene: 0.1,
        threat: 0.1,
        insult: insult,
        identity_attack: 0.1
      }
    end

    defp answer(scores) do
      {200, [], Jason.encode!(%{model: "original", scores: Map.from_struct(scores)})}
    end

    defp answers, do: [answer(scores(0.9, 0.2)), answer(scores(0.3, 0.7))]

    defp sent, do: for(request <- requests(), do: Jason.decode!(request.body)["text"])

    test "is sent in segments, and analyze returns each score's highest" do
      assert {:ok, result} = DetoxifySh.analyze(client(answers()), @long)
      assert result == %DetoxifySh.Result{model: "original", scores: scores(0.9, 0.7)}

      assert [_first, _second] = sent = sent()
      assert Enum.join(sent) == @long
    end

    test "gives analyze_segments one result per segment, and a list of one for a short text" do
      client = client(answers())

      assert DetoxifySh.analyze_segments(client, @long) ==
               {:ok,
                [
                  %DetoxifySh.Result{model: "original", scores: scores(0.9, 0.2)},
                  %DetoxifySh.Result{model: "original", scores: scores(0.3, 0.7)}
                ]}

      assert {:ok, [%DetoxifySh.Result{}]} = DetoxifySh.analyze_segments(client, "short")
      assert [%DetoxifySh.Result{}] = DetoxifySh.analyze_segments!(client, "short")
    end

    test "caches each segment, so a repeat sends nothing and the cache keeps each one's own scores" do
      client = client(answers())
      assert {:ok, %{scores: highest}} = DetoxifySh.analyze(client, @long)
      assert highest == scores(0.9, 0.7)

      assert {:ok, %{scores: ^highest}} = DetoxifySh.analyze(client, @long)
      assert {:ok, [first, second]} = DetoxifySh.analyze_segments(client, @long)
      assert {first.scores, second.scores} == {scores(0.9, 0.2), scores(0.3, 0.7)}
      assert length(requests()) == 2
      assert DetoxifySh.Cache.size(DetoxifySh.Cache) == 2
    end

    test "stops at the first segment that fails, and returns its error" do
      client = client([answer(scores(0.9, 0.2)), error(400, "invalid_request")])
      text = @long <> @long

      assert {:error, %DetoxifySh.InvalidRequestError{}} = DetoxifySh.analyze(client, text)
      assert length(requests()) == 2

      assert_raise DetoxifySh.InvalidRequestError, fn ->
        DetoxifySh.analyze_segments!(client, text)
      end
    end

    test "is sent whole with split_long_texts off" do
      client = client([answer(scores(0.1, 0.1))], split_long_texts: false)

      assert {:ok, [_one]} = DetoxifySh.analyze_segments(client, @long)
      assert sent() == [@long]
    end

    test "split_long_texts comes from configuration when not given" do
      Application.put_env(:detoxify_sh, :split_long_texts, false)
      assert DetoxifySh.new().split_long_texts == false
      assert DetoxifySh.new(split_long_texts: true).split_long_texts == true
    end
  end

  describe "the cache" do
    test "answers the same text again without a request" do
      client = client([ok()])
      {:ok, first} = DetoxifySh.analyze(client, "hello")
      {:ok, second} = DetoxifySh.analyze(client, "hello")
      assert first == second
      assert length(requests()) == 1

      DetoxifySh.analyze(client, "other")
      assert length(requests()) == 1
    end

    test "is shared by clients of the same API, through the default cache" do
      DetoxifySh.analyze(client([ok()]), "hello")
      DetoxifySh.analyze(client([ok()]), "hello")
      assert length(requests()) == 1
    end

    test "keeps results apart for different APIs" do
      DetoxifySh.analyze(client([ok()]), "hello")
      DetoxifySh.analyze(client([ok()], base_url: "https://api.example.test"), "hello")
      assert length(requests()) == 2
    end

    test "never keeps an error" do
      client = client([error(500, "internal_error"), ok()])
      assert {:error, %DetoxifySh.ServiceUnavailableError{}} = DetoxifySh.analyze(client, "hello")
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert {:ok, _} = DetoxifySh.analyze(client, "hello")
      assert length(requests()) == 2
    end

    test "cache: false asks every time" do
      client = client([ok()], cache: false)
      DetoxifySh.analyze(client, "hello")
      DetoxifySh.analyze(client, "hello")
      assert length(requests()) == 2
    end

    test "a cache of the caller's own" do
      start_supervised!({DetoxifySh.Cache, name: __MODULE__.Own, max_size: 1})
      client = client([ok()], cache: __MODULE__.Own)
      DetoxifySh.analyze(client, "a")
      DetoxifySh.analyze(client, "a")
      DetoxifySh.analyze(client, "b")
      DetoxifySh.analyze(client, "a")
      assert length(requests()) == 3
      assert DetoxifySh.Cache.size(DetoxifySh.Cache) == 0
    end
  end

  test "the version is mix.exs's" do
    assert DetoxifySh.version() == Mix.Project.config()[:version]
  end
end
