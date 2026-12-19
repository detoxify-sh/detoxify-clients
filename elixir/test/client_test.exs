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
    DetoxifySh.KeyStore.clear()

    on_exit(fn ->
      if saved, do: System.put_env("DETOXIFY_API_KEY", saved)

      for key <- [
            :api_key,
            :base_url,
            :timeout,
            :max_retries,
            :split_long_texts,
            :model,
            :mode,
            :publishable_key
          ],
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

  # Answers as the model the request names would: one score for any but the default.
  defmodule ModelApi do
    @six %{
      toxicity: 0.5,
      severe_toxicity: 0.1,
      obscene: 0.2,
      threat: 0,
      insult: 0.3,
      identity_attack: 0.4
    }

    def run(request) do
      send(self(), {:request, request})

      body =
        case Jason.decode!(request.body) do
          %{"model" => model} when model != "detoxify" ->
            %{model: model, scores: %{toxicity: 0.9}}

          _ ->
            %{model: "detoxify", scores: @six}
        end

      {request, Req.Response.new(status: 200, body: Jason.encode!(body))}
    end
  end

  defp ok, do: {200, [], Jason.encode!(%{model: "detoxify", scores: @scores})}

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
      assert_raise ArgumentError, fn -> DetoxifySh.new(model: "") end
      assert_raise ArgumentError, fn -> DetoxifySh.new(model: :textdetox) end
    end

    test "the client's inspected form leaves out the key" do
      refute inspect(DetoxifySh.new(api_key: @key)) =~ @key
    end
  end

  describe "analyze" do
    test "returns the result as structs, with every score a float" do
      assert {:ok, %DetoxifySh.Result{model: "detoxify", scores: scores}} =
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

  describe "a model" do
    defp bodies, do: for(request <- requests(), do: Jason.decode!(request.body))

    test "is none by default, and then none is sent" do
      client = client([ok()], cache: false)
      assert client.model == nil
      DetoxifySh.analyze(client, "hi")
      assert bodies() == [%{"text" => "hi"}]
    end

    test "is named for every call, and a call may name another" do
      client = client([], cache: false, model: "textdetox", req_options: [adapter: ModelApi])
      assert client.model == "textdetox"

      assert {:ok, %DetoxifySh.Result{model: "textdetox", scores: scores}} =
               DetoxifySh.analyze(client, "hi")

      # The scores the model does not return are nil.
      assert scores == %DetoxifySh.Scores{toxicity: 0.9}
      assert scores.insult == nil

      assert %DetoxifySh.Result{model: "another"} =
               DetoxifySh.analyze!(client, "hi", model: "another")

      assert [%DetoxifySh.Result{model: "detoxify", scores: %{insult: 0.3}}] =
               DetoxifySh.analyze_segments!(client, "hi", model: "detoxify")

      # A call that names none, or nil, is the client's.
      DetoxifySh.analyze(client, "hi", model: nil)

      assert bodies() == [
               %{"text" => "hi", "model" => "textdetox"},
               %{"text" => "hi", "model" => "another"},
               %{"text" => "hi", "model" => "detoxify"},
               %{"text" => "hi", "model" => "textdetox"}
             ]
    end

    test "comes from configuration when not given" do
      Application.put_env(:detoxify_sh, :model, "textdetox")
      assert DetoxifySh.new().model == "textdetox"
      assert DetoxifySh.new(model: "another").model == "another"
      assert DetoxifySh.new(model: nil).model == nil
    end

    test "a call refuses a model that is not a name, and an option it does not know" do
      client = client([ok()])
      assert_raise ArgumentError, fn -> DetoxifySh.analyze(client, "hi", model: "") end
      assert_raise ArgumentError, fn -> DetoxifySh.analyze(client, "hi", model: 7) end
      assert_raise ArgumentError, fn -> DetoxifySh.analyze_segments(client, "hi", modle: "x") end
      assert requests() == []
    end

    test "must answer with toxicity, whatever the model" do
      one = fn model, scores -> {200, [], Jason.encode!(%{model: model, scores: scores})} end
      client = client([one.("textdetox", %{insult: 0.3})], cache: false)

      assert {:error, %DetoxifySh.Error{code: "unexpected_response"}} =
               DetoxifySh.analyze(client, "hi", model: "textdetox")

      client = client([one.("detoxify", %{insult: 0.3})], cache: false)

      assert {:error, %DetoxifySh.Error{code: "unexpected_response"}} =
               DetoxifySh.analyze(client, "hi")

      # The default model's answer is read like any other's: toxicity alone is a result.
      client = client([one.("detoxify", %{toxicity: 0.3})], cache: false)

      assert {:ok, %{model: "detoxify", scores: %DetoxifySh.Scores{toxicity: 0.3, insult: nil}}} =
               DetoxifySh.analyze(client, "hi")

      # Whichever of the known scores a later model answers with as numbers, and nothing else.
      answer = one.("later", %{toxicity: 1, insult: 0.3, threat: "high", a_new_score: 0.5})

      assert {:ok, %{scores: scores}} =
               DetoxifySh.analyze(client([answer], cache: false), "hi", model: "later")

      assert scores == %DetoxifySh.Scores{toxicity: 1.0, insult: 0.3}
    end

    test "has its own longest text, and one unknown here the default's" do
      assert DetoxifySh.max_text_lengths() ==
               %{
                 "detoxify" => 12_000,
                 "unbiased" => 2_000,
                 "multilingual" => 12_000,
                 "textdetox" => 1_500,
                 "granite" => 12_000
               }

      text = String.duplicate("a", 1_500) <> "b"
      client = client([], cache: false, req_options: [adapter: ModelApi])

      assert {:ok, [_, _]} = DetoxifySh.analyze_segments(client, text, model: "textdetox")
      assert {:ok, [_]} = DetoxifySh.analyze_segments(client, text, model: "another")
      assert {:ok, [_]} = DetoxifySh.analyze_segments(client, text)
    end

    test "over segments has the highest of each score the first segment has" do
      answer = fn scores -> {200, [], Jason.encode!(%{model: "later", scores: scores})} end

      answers = [
        answer.(%{toxicity: 0.2, insult: 0.5}),
        answer.(%{toxicity: 0.9, threat: 0.8}),
        answer.(%{toxicity: 0.4, insult: 0.1})
      ]

      text = String.duplicate("a", 2 * DetoxifySh.max_text_length()) <> "b"

      assert {:ok, result} =
               DetoxifySh.analyze(client(answers, cache: false), text, model: "later")

      assert result.scores == %DetoxifySh.Scores{toxicity: 0.9, insult: 0.5}
    end

    test "with a seventh score has the highest of it among segments" do
      answer = fn sexual_explicit ->
        scores = Map.put(@scores, "sexual_explicit", sexual_explicit)
        {200, [], Jason.encode!(%{model: "unbiased", scores: scores})}
      end

      # Longer than the model takes at once, so it is sent as two segments.
      text = String.duplicate("a", 1_500) <> " " <> String.duplicate("b", 1_500)
      client = client([answer.(0.2), answer.(0.7)], cache: false, model: "unbiased")

      assert {:ok, %{model: "unbiased", scores: scores}} = DetoxifySh.analyze(client, text)
      assert scores.sexual_explicit == 0.7
      assert scores.insult == 0.3
      assert length(requests()) == 2

      # The default model is never asked for it.
      assert {:ok, %{scores: %{sexual_explicit: nil}}} = DetoxifySh.analyze(client([ok()]), "hi")
    end

    test "that the account may not use is a PermissionDeniedError" do
      refused = error(403, "model_not_allowed", %{help_url: "https://console.example.test/plan/"})

      assert {:error, %DetoxifySh.PermissionDeniedError{code: "model_not_allowed"} = error} =
               DetoxifySh.analyze(client([refused], model: "textdetox"), "hi")

      assert error.help_url == "https://console.example.test/plan/"
      assert length(requests()) == 1
    end
  end

  describe "a long text" do
    @long String.duplicate("First part. ", 900) <> String.duplicate("Second part. ", 600)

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
      {200, [], Jason.encode!(%{model: "detoxify", scores: Map.from_struct(scores)})}
    end

    defp answers, do: [answer(scores(0.9, 0.2)), answer(scores(0.3, 0.7))]

    defp sent, do: for(request <- requests(), do: Jason.decode!(request.body)["text"])

    test "is sent in segments, and analyze returns each score's highest" do
      assert {:ok, result} = DetoxifySh.analyze(client(answers()), @long)
      assert result == %DetoxifySh.Result{model: "detoxify", scores: scores(0.9, 0.7)}

      assert [_first, _second] = sent = sent()
      assert Enum.join(sent) == @long
    end

    test "gives analyze_segments one result per segment, and a list of one for a short text" do
      client = client(answers())

      assert DetoxifySh.analyze_segments(client, @long) ==
               {:ok,
                [
                  %DetoxifySh.Result{model: "detoxify", scores: scores(0.9, 0.2)},
                  %DetoxifySh.Result{model: "detoxify", scores: scores(0.3, 0.7)}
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

    test "keeps each model's answer for a text apart, and no model's as the default's" do
      client = client([], req_options: [adapter: ModelApi])

      for _round <- 1..2 do
        assert {:ok, %{model: "detoxify"} = plain} = DetoxifySh.analyze(client, "hi")

        assert {:ok, %{scores: %DetoxifySh.Scores{toxicity: 0.9, insult: nil}}} =
                 DetoxifySh.analyze(client, "hi", model: "textdetox")

        # The default model named is no model named: one entry, so never sent.
        assert {:ok, ^plain} = DetoxifySh.analyze(client, "hi", model: "detoxify")
      end

      # The client's own model and a call's are one model, and one entry.
      DetoxifySh.analyze(client([], req_options: [adapter: ModelApi], model: "textdetox"), "hi")

      # A text that looks like a model and a text is still only a text.
      DetoxifySh.analyze(client, "textdetoxhi")

      assert bodies() == [
               %{"text" => "hi"},
               %{"text" => "hi", "model" => "textdetox"},
               %{"text" => "textdetoxhi"}
             ]

      assert DetoxifySh.Cache.size(DetoxifySh.Cache) == 3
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

  describe "asynchronous calls" do
    defp accepted(id \\ String.duplicate("a", 64)) do
      {202, [], Jason.encode!(%{id: id, status: "pending", environment: "production"})}
    end

    defp pending, do: {200, [], Jason.encode!(%{id: "abc", status: "pending"})}

    # Scores for analyze, a 202 for submit: told apart by the environment in the body.
    defmodule EitherApi do
      def run(request) do
        send(self(), {:request, request})

        response =
          case Jason.decode!(request.body) do
            %{"environment" => environment} ->
              body = %{id: String.duplicate("a", 64), status: "pending", environment: environment}
              Req.Response.new(status: 202, body: Jason.encode!(body))

            _ ->
              body = %{model: "detoxify", scores: %{toxicity: 0.5}}
              Req.Response.new(status: 200, body: Jason.encode!(body))
          end

        {request, response}
      end
    end

    defp environments do
      for request <- requests(), do: Jason.decode!(request.body)["environment"]
    end

    test "submit sends the text and the environment, and returns where the result will be" do
      client = client([accepted()])

      assert {:ok, submission} =
               DetoxifySh.submit(client, "hello", "production", model: "granite")

      assert submission == %DetoxifySh.Submission{
               id: String.duplicate("a", 64),
               status: "pending",
               environment: "production"
             }

      assert submission == DetoxifySh.submit!(client, "hello", "production", model: "granite")

      assert [request, _] = requests()
      assert request.method == :post
      assert URI.to_string(request.url) == "https://api.detoxify.sh/v1/analyze"

      assert Jason.decode!(request.body) ==
               %{"text" => "hello", "model" => "granite", "environment" => "production"}
    end

    test "submit is never answered from the cache, and never fills it" do
      client = client([], req_options: [adapter: EitherApi])

      # A result in the cache is not an answer to submit: the call must reach the API.
      {:ok, _} = DetoxifySh.analyze(client, "hello")
      {:ok, _} = DetoxifySh.submit(client, "hello", "production")
      {:ok, _} = DetoxifySh.submit(client, "hello", "production")
      assert environments() == [nil, "production", "production"]

      # And a submission is not a result: analyze of a text only submitted still asks.
      {:ok, _} = DetoxifySh.submit(client, "another", "production")
      {:ok, [_]} = DetoxifySh.submit_large(client, "one more", "production")
      {:ok, _} = DetoxifySh.analyze(client, "another")
      {:ok, _} = DetoxifySh.analyze(client, "one more")
      assert environments() == ["production", "production", nil, nil]
    end

    test "submit neither reads nor writes a store" do
      test = self()

      defmodule WatchedStore do
        def get(_key, test: test), do: send(test, :store_read) && {:ok, nil}
        def set(_key, _value, _ttl, test: test), do: send(test, :store_written) && :ok
      end

      client = client([accepted()], cache: {WatchedStore, test: test})

      assert {:ok, _} = DetoxifySh.submit(client, "hello", "production")
      assert {:ok, [_]} = DetoxifySh.submit_large(client, "hello", "production")
      refute_received :store_read
      refute_received :store_written
    end

    test "submit_large cuts a long text whatever :split_long_texts says" do
      text = String.duplicate("This is a sentence. ", 1250)

      client =
        client([accepted("one"), accepted("two"), accepted("three")], split_long_texts: false)

      assert {:ok, submissions} = DetoxifySh.submit_large(client, text, "production")
      assert Enum.map(submissions, & &1.id) == ["one", "two", "three"]
      assert [%DetoxifySh.Submission{} | _] = DetoxifySh.submit_large!(client, text, "production")

      sent = for request <- Enum.take(requests(), 3), do: Jason.decode!(request.body)["text"]
      assert Enum.join(sent) == text
    end

    test "get_result sends a GET with no body and no content type" do
      client = client([pending()])

      assert {:ok, %DetoxifySh.AsyncResult{id: "abc", status: :pending, result: nil, error: nil}} =
               DetoxifySh.get_result(client, "abc")

      assert [request] = requests()
      assert request.method == :get
      assert URI.to_string(request.url) == "https://api.detoxify.sh/v1/results/abc"
      assert request.body == nil
      assert Req.Request.get_header(request, "content-type") == []
      assert Req.Request.get_header(request, "authorization") == ["Bearer " <> @key]
    end

    test "get_result returns a completed result's scores, and a failed one's reason" do
      completed =
        {200, [],
         Jason.encode!(%{
           id: "abc",
           status: "completed",
           result: %{model: "granite", scores: %{toxicity: 0.9}}
         })}

      assert %DetoxifySh.AsyncResult{
               status: :completed,
               result: %DetoxifySh.Result{
                 model: "granite",
                 scores: %DetoxifySh.Scores{toxicity: 0.9, insult: nil}
               },
               error: nil
             } = DetoxifySh.get_result!(client([completed]), "abc")

      failed =
        {200, [],
         Jason.encode!(%{
           id: "abc",
           status: "failed",
           error: %{code: "analysis_timeout", message: "Timed out."}
         })}

      # Returned, not raised: the call for the result succeeded.
      assert %DetoxifySh.AsyncResult{
               status: :failed,
               result: nil,
               error: %{code: "analysis_timeout", message: "Timed out."}
             } = DetoxifySh.get_result!(client([failed]), "abc")
    end

    test "get_result never keeps what it fetched" do
      client = client([pending()])
      DetoxifySh.get_result(client, "abc")
      DetoxifySh.get_result(client, "abc")
      assert length(requests()) == 2
    end

    test "the id is one segment of the path, whatever it holds" do
      DetoxifySh.get_result(client([pending()]), "a/b c?é~._-")
      assert [request] = requests()
      assert request.url.path == "/v1/results/a%2Fb%20c%3F%C3%A9~._-"
      assert request.url.query == nil
    end

    test "refuses no environment, and a text or an id that is not a string, before sending" do
      client = client([accepted()])

      for attempt <- [
            fn -> DetoxifySh.submit(client, "hello", nil) end,
            fn -> DetoxifySh.submit(client, "hello", "") end,
            fn -> DetoxifySh.submit(client, "hello", :production) end,
            fn -> DetoxifySh.submit(client, 5, "production") end,
            fn -> DetoxifySh.submit(client, <<0xFF>>, "production") end,
            fn -> DetoxifySh.submit(client, "hello", "production", environment: "other") end,
            fn -> DetoxifySh.submit_large(client, "hello", 7) end,
            fn -> DetoxifySh.submit_large(client, "hello", "production", model: "") end,
            fn -> DetoxifySh.get_result(client, "") end,
            fn -> DetoxifySh.get_result(client, nil) end,
            fn -> DetoxifySh.wait_for_result(client, nil) end,
            fn -> DetoxifySh.wait_for_result(client, "abc", timeout: -1) end,
            fn -> DetoxifySh.wait_for_result(client, "abc", timeout_ms: 5) end
          ] do
        assert_raise ArgumentError, attempt
      end

      assert requests() == []
    end

    test "are refused in client mode, before anything is sent" do
      client = client([accepted()], api_key: nil, publishable_key: "dtxp_unit_key")

      for outcome <- [
            DetoxifySh.submit(client, "hello", "production"),
            DetoxifySh.submit_large(client, "hello", "production"),
            DetoxifySh.get_result(client, "abc"),
            DetoxifySh.wait_for_result(client, "abc")
          ] do
        assert {:error, %DetoxifySh.Error{code: "invalid_configuration", status: nil} = error} =
                 outcome

        refute error.message =~ "dtxp_unit_key"
      end

      assert_raise DetoxifySh.Error, fn -> DetoxifySh.submit!(client, "hello", "production") end
      assert requests() == []
    end

    test "wait_for_result asks at once, then waits through the client's sleep" do
      test = self()

      completed =
        {200, [],
         Jason.encode!(%{
           id: "abc",
           status: "completed",
           result: %{model: "detoxify", scores: @scores}
         })}

      responses = List.duplicate(pending(), 6) ++ [completed]
      client = client(responses, sleep: fn milliseconds -> send(test, {:slept, milliseconds}) end)

      assert %DetoxifySh.AsyncResult{status: :completed} =
               DetoxifySh.wait_for_result!(client, "abc")

      assert length(requests()) == 7

      for milliseconds <- [500, 1000, 2000, 4000, 5000, 5000] do
        assert_received {:slept, ^milliseconds}
      end

      refute_received {:slept, _}
    end

    test "wait_for_result says how long it waited when it gives up" do
      client = client([pending()])

      assert {:error, %DetoxifySh.Error{code: "wait_timeout", status: nil, message: message}} =
               DetoxifySh.wait_for_result(client, "abc", timeout: 1_000)

      assert message =~ "0.5 seconds"
      # Asked, waited half a second, asked: a second more would pass the limit.
      assert length(requests()) == 2

      assert {:error, %DetoxifySh.Error{code: "wait_timeout", message: message}} =
               DetoxifySh.wait_for_result(client, "abc", timeout: 0)

      assert message =~ "after 0 seconds"
      assert length(requests()) == 1

      assert_raise DetoxifySh.Error, ~r/1\.5 seconds/, fn ->
        DetoxifySh.wait_for_result!(client, "abc", timeout: 2_000)
      end
    end

    test "wait_for_result returns what get_result does when it fails" do
      client = client([pending(), error(404, "not_found")])

      assert {:error, %DetoxifySh.Error{code: "not_found", status: 404}} =
               DetoxifySh.wait_for_result(client, "abc")

      assert length(requests()) == 2
    end

    test "plan_required is a permission error, with where to get a plan" do
      client =
        client([error(403, "plan_required", %{help_url: "https://console.example.test/plan/"})])

      assert {:error,
              %DetoxifySh.PermissionDeniedError{
                code: "plan_required",
                status: 403,
                help_url: "https://console.example.test/plan/"
              }} = DetoxifySh.submit(client, "hello", "production")

      assert length(requests()) == 1
    end

    test "a 202 is submit's answer only" do
      assert {:error, %DetoxifySh.Error{code: "unexpected_response", status: 202}} =
               DetoxifySh.analyze(client([accepted()]), "hello")

      assert {:error, %DetoxifySh.Error{code: "unexpected_response", status: 200}} =
               DetoxifySh.submit(client([ok()]), "hello", "production")

      assert length(requests()) == 2
    end
  end

  describe "client mode" do
    defp expired, do: error(401, "publishable_key_expired")

    defp authorizations do
      for request <- requests(), do: Req.Request.get_header(request, "authorization")
    end

    defp configuration(make) do
      make.()
      "no error"
    rescue
      error in DetoxifySh.Error -> error.code
    end

    # A fake API for calls made from several processes at once: FakeApi answers from the
    # calling process's own dictionary. This one refuses the key named as expired.
    defmodule ExpiringApi do
      def run(request) do
        [authorization] = Req.Request.get_header(request, "authorization")

        {status, body} =
          if authorization == "Bearer dtxp_1",
            do: {401, %{error: %{code: "publishable_key_expired", message: "Expired."}}},
            else: {200, %{model: "detoxify", scores: %{}}}

        scores = for field <- DetoxifySh.Scores.fields(), into: %{}, do: {field, 0.1}
        body = if status == 200, do: %{body | scores: scores}, else: body
        {request, Req.Response.new(status: status, body: Jason.encode!(body))}
      end
    end

    test "is server unless asked for, by option or configuration" do
      assert DetoxifySh.new().mode == :server
      assert DetoxifySh.new(mode: :client).mode == :client

      Application.put_env(:detoxify_sh, :mode, :client)
      assert DetoxifySh.new().mode == :client
      assert DetoxifySh.new(mode: :server).mode == :server
    end

    test "is client, unasked, when given a publishable key or a way to fetch one" do
      System.put_env("DETOXIFY_API_KEY", "dtx_from_env")

      for given <- ["dtxp_app", fn -> "dtxp_app" end] do
        Process.put(FakeApi, [ok()])

        client =
          DetoxifySh.new(publishable_key: given, cache: false, req_options: [adapter: FakeApi])

        assert client.mode == :client
        assert client.api_key == nil
        DetoxifySh.analyze(client, "hi")

        # Client mode, so an API key given beside it is refused.
        assert configuration(fn -> DetoxifySh.new(api_key: @key, publishable_key: given) end) ==
                 "invalid_configuration"

        assert configuration(fn -> DetoxifySh.new(mode: :server, publishable_key: given) end) ==
                 "invalid_configuration"
      end

      assert authorizations() == [["Bearer dtxp_app"], ["Bearer dtxp_app"]]
    end

    test "refuses a mode it does not know" do
      assert_raise ArgumentError, fn -> DetoxifySh.new(mode: :browser) end
      assert_raise ArgumentError, fn -> DetoxifySh.new(mode: "client") end
    end

    test "sends the publishable key, and never reads the environment" do
      System.put_env("DETOXIFY_API_KEY", "dtx_from_env")

      DetoxifySh.analyze(
        client([ok()], api_key: nil, mode: :client, publishable_key: "dtxp_app"),
        "hi"
      )

      Process.put(FakeApi, [ok()])

      client =
        DetoxifySh.new(mode: :client, req_options: [adapter: FakeApi], sleep: fn _ -> :ok end)

      assert client.api_key == nil
      DetoxifySh.analyze(client, "hello")

      assert authorizations() == [["Bearer dtxp_app"], []]
    end

    test "refuses an API key, given or configured, and one given as the publishable key" do
      assert configuration(fn -> DetoxifySh.new(mode: :client, api_key: "dtx_secret") end) ==
               "invalid_configuration"

      assert configuration(fn -> DetoxifySh.new(mode: :client, publishable_key: "dtx_secret") end) ==
               "invalid_configuration"

      Application.put_env(:detoxify_sh, :api_key, "dtx_configured")
      assert configuration(fn -> DetoxifySh.new(mode: :client) end) == "invalid_configuration"
      assert DetoxifySh.new(mode: :client, api_key: nil).api_key == nil
    end

    test "server mode refuses a publishable key, wherever it comes from" do
      for make <- [
            fn -> DetoxifySh.new(api_key: "dtxp_misplaced") end,
            fn ->
              DetoxifySh.new(mode: :server, api_key: @key, publishable_key: "dtxp_misplaced")
            end,
            fn ->
              DetoxifySh.new(
                mode: :server,
                api_key: @key,
                publishable_key: fn -> "dtxp_fetched" end
              )
            end,
            fn ->
              System.put_env("DETOXIFY_API_KEY", "dtxp_misplaced")
              DetoxifySh.new()
            end
          ] do
        assert configuration(make) == "invalid_configuration"
        System.delete_env("DETOXIFY_API_KEY")
      end
    end

    test "refuses a device key in either mode: this client does not sign requests" do
      assert configuration(fn -> DetoxifySh.new(api_key: @key, device_key: "thumbprint") end) ==
               "invalid_configuration"

      assert configuration(fn ->
               DetoxifySh.new(mode: :client, publishable_key: "dtxp_a", device_key: "thumbprint")
             end) == "invalid_configuration"
    end

    test "refuses a publishable key that is neither a string nor a function of no arguments" do
      assert_raise ArgumentError, fn -> DetoxifySh.new(mode: :client, publishable_key: 42) end

      assert_raise ArgumentError, fn ->
        DetoxifySh.new(mode: :client, publishable_key: fn _ -> "dtxp_a" end)
      end
    end

    test "never puts a refused key in the error" do
      for make <- [
            fn -> DetoxifySh.new(mode: :client, api_key: "dtx_secret_value") end,
            fn -> DetoxifySh.new(mode: :client, publishable_key: "dtx_secret_value") end,
            fn -> DetoxifySh.new(api_key: "dtxp_secret_value") end
          ] do
        error = assert_raise DetoxifySh.Error, make
        refute Exception.message(error) =~ "secret_value"
        refute inspect(error) =~ "secret_value"
      end
    end

    test "the client's inspected form leaves out the publishable key" do
      refute inspect(DetoxifySh.new(mode: :client, publishable_key: "dtxp_app_key")) =~ "app_key"
    end

    test "fetches a key once for calls made together, and keeps it for later ones" do
      test = self()

      client =
        DetoxifySh.new(
          mode: :client,
          cache: false,
          req_options: [adapter: ExpiringApi],
          publishable_key: fn ->
            send(test, :fetched)
            Process.sleep(20)
            "dtxp_2"
          end
        )

      ["a", "b", "c"]
      |> Enum.map(&Task.async(fn -> DetoxifySh.analyze(client, &1) end))
      |> Task.await_many()
      |> Enum.each(&assert {:ok, _} = &1)

      assert {:ok, _} = DetoxifySh.analyze(client, "d")
      assert_received :fetched
      refute_received :fetched
    end

    test "keeps the key for a client made again with the same function, not for another's" do
      first = fn -> {:ok, "dtxp_first"} end
      second = fn -> "dtxp_second" end
      options = [api_key: nil, mode: :client, cache: false]

      DetoxifySh.analyze(client([ok()], options ++ [publishable_key: first]), "a")
      DetoxifySh.analyze(client([ok()], options ++ [publishable_key: second]), "a")

      counted = fn ->
        send(self(), :fetched)
        first.()
      end

      DetoxifySh.analyze(client([ok()], options ++ [publishable_key: counted]), "a")
      DetoxifySh.analyze(client([ok()], options ++ [publishable_key: counted]), "b")

      assert authorizations() ==
               [["Bearer dtxp_first"], ["Bearer dtxp_second"]] ++
                 List.duplicate(["Bearer dtxp_first"], 2)

      assert_received :fetched
      refute_received :fetched
    end

    test "replaces an expired key once for calls that find it expired together" do
      fetches = :counters.new(1, [])

      client =
        DetoxifySh.new(
          mode: :client,
          cache: false,
          req_options: [adapter: ExpiringApi],
          publishable_key: fn ->
            :counters.add(fetches, 1, 1)
            "dtxp_#{:counters.get(fetches, 1)}"
          end
        )

      # The first call leaves dtxp_2 as the key; put the expired one back for the three.
      assert {:ok, _} = DetoxifySh.analyze(client, "first")
      assert :counters.get(fetches, 1) == 2
      DetoxifySh.KeyStore.clear()
      :counters.put(fetches, 1, 0)

      ["a", "b", "c"]
      |> Enum.map(&Task.async(fn -> DetoxifySh.analyze(client, &1) end))
      |> Task.await_many()
      |> Enum.each(&assert {:ok, _} = &1)

      assert :counters.get(fetches, 1) == 2
    end

    test "replaces an expired key once for each call, and then returns the error" do
      fetches = :counters.new(1, [])

      client =
        client([expired()],
          api_key: nil,
          mode: :client,
          publishable_key: fn ->
            :counters.add(fetches, 1, 1)
            "dtxp_#{:counters.get(fetches, 1)}"
          end
        )

      assert {:error, %DetoxifySh.AuthenticationError{code: "publishable_key_expired"}} =
               DetoxifySh.analyze(client, "hi")

      assert authorizations() == [["Bearer dtxp_1"], ["Bearer dtxp_2"]]
    end

    test "refuses an API key its key function returns, without sending it" do
      client =
        client([ok()],
          api_key: nil,
          mode: :client,
          publishable_key: fn -> "dtx_leaked_from_the_server" end
        )

      assert {:error, %DetoxifySh.Error{code: "invalid_configuration", status: nil} = error} =
               DetoxifySh.analyze(client, "hi")

      refute Exception.message(error) =~ "leaked"
      refute inspect(error) =~ "leaked"
      assert requests() == []

      for other <- [fn -> nil end, fn -> {:ok, 42} end, fn -> "" end] do
        client = client([ok()], api_key: nil, mode: :client, publishable_key: other)

        assert {:error, %DetoxifySh.Error{code: "invalid_configuration"}} =
                 DetoxifySh.analyze(client, "hi")
      end

      assert requests() == []
    end

    test "passes on what its key function raises or returns as an error, and asks again next time" do
      for {failure, check} <- [
            {fn -> raise "your server said no" end,
             fn client ->
               assert_raise RuntimeError, "your server said no", fn ->
                 DetoxifySh.analyze(client, "hi")
               end
             end},
            {fn -> {:error, :your_server_said_no} end,
             fn client ->
               assert DetoxifySh.analyze(client, "hi") == {:error, :your_server_said_no}
               assert_raise RuntimeError, fn -> DetoxifySh.analyze!(client, "hi") end
             end}
          ] do
        fail? = :counters.new(1, [])
        :counters.put(fail?, 1, 1)

        client =
          client([ok()],
            api_key: nil,
            mode: :client,
            # Or the second failure's call would be answered from the first's result.
            cache: false,
            publishable_key: fn ->
              if :counters.get(fail?, 1) == 1, do: failure.(), else: "dtxp_ok"
            end
          )

        check.(client)
        assert requests() == []

        :counters.put(fail?, 1, 0)
        assert {:ok, _} = DetoxifySh.analyze(client, "hi")
        assert authorizations() == [["Bearer dtxp_ok"]]
      end
    end

    test "returns an expired fixed key as an AuthenticationError" do
      client = client([expired()], api_key: nil, mode: :client, publishable_key: "dtxp_fixed")
      assert {:error, %DetoxifySh.AuthenticationError{}} = DetoxifySh.analyze(client, "hi")
      assert length(requests()) == 1
    end
  end

  describe "create_publishable_key" do
    defp minted(fields \\ %{}) do
      {200, [],
       Jason.encode!(
         Map.merge(
           %{
             id: "pk_1",
             publishable_key: "dtxp_minted_key",
             expires_at: "2030-01-01T00:10:00.000Z",
             allowed_origins: nil,
             device_key: nil,
             max_units: nil,
             label: nil
           },
           fields
         )
       )}
    end

    test "sends what was given under the API's names, and returns the key" do
      client = client([minted(%{allowed_origins: ["https://app.example.com"], max_units: 200})])

      assert {:ok, key} =
               DetoxifySh.create_publishable_key(client,
                 expires_in: 600,
                 allowed_origins: ["https://app.example.com"],
                 device_key: "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I",
                 max_units: 200,
                 label: nil
               )

      assert key == %DetoxifySh.PublishableKey{
               id: "pk_1",
               key: "dtxp_minted_key",
               expires_at: "2030-01-01T00:10:00.000Z",
               allowed_origins: ["https://app.example.com"],
               device_key: nil,
               max_units: 200,
               label: nil
             }

      refute inspect(key) =~ "minted_key"

      [request] = requests()
      assert URI.to_string(request.url) == "https://api.detoxify.sh/v1/publishable-keys"
      assert Req.Request.get_header(request, "authorization") == ["Bearer " <> @key]

      assert Jason.decode!(request.body) == %{
               "expires_in" => 600,
               "allowed_origins" => ["https://app.example.com"],
               "device_key" => "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I",
               "max_units" => 200
             }
    end

    test "sends an empty object with no options, and is never cached" do
      client = client([minted()])
      assert {:ok, _} = DetoxifySh.create_publishable_key(client)
      assert %DetoxifySh.PublishableKey{} = DetoxifySh.create_publishable_key!(client)
      assert [%{body: "{}"}, %{body: "{}"}] = requests()
      assert DetoxifySh.Cache.size(DetoxifySh.Cache) == 0
    end

    test "is refused in client mode and without an API key, and nothing is sent" do
      for client <- [
            client([minted()], api_key: nil, mode: :client, publishable_key: "dtxp_app"),
            client([minted()], api_key: nil)
          ] do
        assert {:error, %DetoxifySh.Error{code: "invalid_configuration", status: nil}} =
                 DetoxifySh.create_publishable_key(client)

        assert_raise DetoxifySh.Error, fn -> DetoxifySh.create_publishable_key!(client) end
      end

      assert requests() == []
    end

    test "refuses an option it does not know" do
      assert_raise ArgumentError, fn ->
        DetoxifySh.create_publishable_key(client([minted()]), expires: 600)
      end
    end
  end

  test "the version is mix.exs's" do
    assert DetoxifySh.version() == Mix.Project.config()[:version]
  end
end
