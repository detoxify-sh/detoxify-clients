# Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
# DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. Run with
# `mix run examples/analyze.exs`.
# With DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs
# a paid plan) and the result waited for, in place of a call that waits.
options =
  case System.get_env("DETOXIFY_BASE_URL", "") do
    "" -> []
    base_url -> [base_url: base_url]
  end

client = DetoxifySh.new(options)
text = System.get_env("DETOXIFY_TEXT", "hello")

# A score the model does not return is nil, and is left out.
present = fn scores ->
  for {name, score} <- Map.from_struct(scores), score != nil, into: %{}, do: {name, score}
end

outcome =
  case System.get_env("DETOXIFY_EXAMPLE_ENVIRONMENT", "") do
    "" ->
      DetoxifySh.analyze(client, text)

    environment ->
      with {:ok, %DetoxifySh.Submission{id: id}} <- DetoxifySh.submit(client, text, environment),
           do: DetoxifySh.wait_for_result(client, id)
  end

case outcome do
  {:ok, %DetoxifySh.Result{model: model, scores: scores}} ->
    IO.puts(Jason.encode!(%{ok: true, model: model, scores: present.(scores)}))

  {:ok, %DetoxifySh.AsyncResult{id: id, status: :completed, result: result}} ->
    IO.puts(
      Jason.encode!(%{ok: true, id: id, model: result.model, scores: present.(result.scores)})
    )

  {:ok, %DetoxifySh.AsyncResult{id: id, status: :failed, error: error}} ->
    IO.puts(Jason.encode!(%{ok: false, id: id, class: "Error", code: error.code, status: nil}))

  {:error, error} ->
    class = error.__struct__ |> Module.split() |> List.last()
    IO.puts(Jason.encode!(%{ok: false, class: class, code: error.code, status: error.status}))
end
