defmodule DetoxifySh.WebhooksTest do
  # conformance/webhooks.json is what every client must do with no request: a result's id,
  # and checking a delivery. This client is checked against every vector in it.
  use ExUnit.Case, async: true

  alias DetoxifySh.{Error, Result, Scores, WebhookEvent, Webhooks}

  @path Path.expand("../../conformance/webhooks.json", __DIR__)
  @external_resource @path
  @vectors Jason.decode!(File.read!(@path))

  @first hd(@vectors["verifications"])

  defp options(vector) do
    [now: vector["now"]] ++
      if(vector["toleranceSeconds"], do: [tolerance: vector["toleranceSeconds"]], else: [])
  end

  # An event as the file writes it: what it does not have is absent there, and nil here.
  defp as_json(%WebhookEvent{} = event) do
    %{
      "id" => event.id,
      "type" => event.type,
      "created" => event.created,
      "environment" => event.environment,
      "resultId" => event.result_id
    }
    |> Map.merge(if(event.result, do: %{"result" => as_json(event.result)}, else: %{}))
    |> Map.merge(if(event.error, do: %{"error" => as_json(event.error)}, else: %{}))
  end

  defp as_json(%Result{model: model, scores: scores}) do
    present =
      for {field, score} <- Map.from_struct(scores), score != nil, into: %{}, do: {field, score}

    %{"model" => model, "scores" => as_json(present)}
  end

  defp as_json(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  test "lists the API's whitespace" do
    # Each of the file's code points alone cleans to nothing, so its id is the empty text's.
    for point <- @vectors["whitespace"] do
      assert Webhooks.result_id(<<point::utf8>>) == Webhooks.result_id("")
      assert Webhooks.result_id(<<?a, point::utf8, ?b>>) == Webhooks.result_id("a b")
    end

    assert length(@vectors["whitespace"]) == 25
  end

  describe "result_id" do
    for vector <- @vectors["resultIds"] do
      @tag vector: vector
      test vector["name"], %{vector: vector} do
        assert Webhooks.result_id(vector["text"], vector["model"]) == vector["id"]
        assert DetoxifySh.result_id(vector["text"], vector["model"]) == vector["id"]
      end
    end

    test "with no model named is the default model's" do
      assert Webhooks.result_id("hello") == Webhooks.result_id("hello", "detoxify")
      assert Webhooks.result_id("hello") != Webhooks.result_id("hello", "unbiased")
    end

    test "takes only a string" do
      assert_raise ArgumentError, fn -> Webhooks.result_id(5) end
      assert_raise ArgumentError, fn -> Webhooks.result_id("hello", :unbiased) end
      assert_raise ArgumentError, fn -> Webhooks.result_id(<<0xFF>>) end
    end
  end

  describe "verify" do
    for vector <- @vectors["verifications"] do
      @tag vector: vector
      test vector["name"], %{vector: vector} do
        outcome =
          Webhooks.verify(vector["secret"], vector["headers"], vector["body"], options(vector))

        if vector["valid"] do
          assert {:ok, %WebhookEvent{} = event} = outcome
          assert as_json(event) == vector["event"]
        else
          assert {:error, %Error{code: "invalid_webhook", status: nil} = error} = outcome
          # Nothing an attacker could use, or a log should not hold.
          refute Exception.message(error) =~ vector["secret"]
          refute inspect(error) =~ vector["secret"]

          assert_raise Error, fn ->
            Webhooks.verify!(vector["secret"], vector["headers"], vector["body"], options(vector))
          end
        end
      end
    end

    for {vector, index} <- Enum.with_index(@vectors["signatures"]) do
      @tag vector: vector
      test "accepts signature #{index} of the vectors", %{vector: vector} do
        headers = [
          {"webhook-id", vector["id"]},
          {"webhook-timestamp", Integer.to_string(vector["timestamp"])},
          {"webhook-signature", vector["signature"]}
        ]

        # Genuine: whether it is also an event is the body's affair.
        case Webhooks.verify(vector["secret"], headers, vector["body"], now: vector["timestamp"]) do
          {:ok, %WebhookEvent{}} -> :ok
          {:error, error} -> assert error.message =~ "is not an event"
        end
      end
    end

    test "reads the event's result and error as the client reads them" do
      assert {:ok, event} =
               Webhooks.verify(@first["secret"], @first["headers"], @first["body"],
                 now: @first["now"]
               )

      assert %WebhookEvent{
               type: "analysis.completed",
               environment: "production",
               result: %Result{model: "detoxify", scores: %Scores{toxicity: 0.0007}},
               error: nil
             } = event

      assert event ==
               DetoxifySh.verify_webhook!(@first["secret"], @first["headers"], @first["body"],
                 now: @first["now"]
               )
    end

    test "takes the headers however they are held" do
      at = [now: @first["now"]]
      {:ok, event} = Webhooks.verify(@first["secret"], @first["headers"], @first["body"], at)

      # As Plug holds them: a list of pairs, among the request's other headers.
      pairs = [{"content-type", "application/json"} | Map.to_list(@first["headers"])]
      assert {:ok, ^event} = Webhooks.verify(@first["secret"], pairs, @first["body"], at)

      # Names in any case, and a list of values for a repeated header.
      lists = Map.new(@first["headers"], fn {name, value} -> {String.upcase(name), [value]} end)

      assert {:ok, ^event} =
               DetoxifySh.verify_webhook(@first["secret"], lists, @first["body"], at)

      assert_raise ArgumentError, fn ->
        Webhooks.verify(@first["secret"], "webhook-id: 1", @first["body"], at)
      end
    end

    test "signs the body's bytes, whatever they are" do
      # Not UTF-8, so not JSON: genuine by its signature, and then not an event.
      secret = @first["secret"]
      body = <<0xFF, 0xFE, 0x00, "{}">>
      mac = :crypto.mac(:hmac, :sha256, secret, ["dlv_1.1798804800.", body])

      headers = %{
        "webhook-id" => "dlv_1",
        "webhook-timestamp" => "1798804800",
        "webhook-signature" => "v1=" <> Base.encode16(mac, case: :lower)
      }

      assert {:error, %Error{code: "invalid_webhook", message: message}} =
               Webhooks.verify(secret, headers, body, now: 1_798_804_800)

      assert message =~ "is not an event"

      assert {:error, %Error{code: "invalid_webhook", message: message}} =
               Webhooks.verify(secret, headers, body <> " ", now: 1_798_804_800)

      assert message =~ "does not match"
    end

    test "uses the clock when not told the time, so an old delivery is refused" do
      assert {:error, %Error{code: "invalid_webhook", message: message}} =
               Webhooks.verify(@first["secret"], @first["headers"], @first["body"])

      assert message =~ "too far from now"

      # And a delivery signed now is taken.
      now = Integer.to_string(System.os_time(:second))
      mac = :crypto.mac(:hmac, :sha256, @first["secret"], ["dlv_1.", now, ".", @first["body"]])

      headers = [
        {"webhook-id", "dlv_1"},
        {"webhook-timestamp", now},
        {"webhook-signature", "v1=" <> Base.encode16(mac, case: :lower)}
      ]

      assert {:ok, %WebhookEvent{}} = Webhooks.verify(@first["secret"], headers, @first["body"])
    end

    test "refuses to check anything without a secret" do
      for secret <- ["", nil] do
        assert {:error, %Error{code: "invalid_configuration", status: nil}} =
                 Webhooks.verify(secret, @first["headers"], @first["body"], now: @first["now"])
      end
    end

    test "takes only the options it has" do
      assert_raise ArgumentError, fn ->
        Webhooks.verify(@first["secret"], @first["headers"], @first["body"], tolerance_ms: 5)
      end
    end
  end
end
