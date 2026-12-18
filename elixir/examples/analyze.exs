# Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's class and code.
# DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. Run with
# `mix run examples/analyze.exs`.
options =
  case System.get_env("DETOXIFY_BASE_URL", "") do
    "" -> []
    base_url -> [base_url: base_url]
  end

client = DetoxifySh.new(options)

case DetoxifySh.analyze(client, System.get_env("DETOXIFY_TEXT", "hello")) do
  {:ok, %DetoxifySh.Result{model: model, scores: scores}} ->
    # A score the model does not return is nil, and is left out.
    scores =
      for {name, score} <- Map.from_struct(scores), score != nil, into: %{}, do: {name, score}

    IO.puts(Jason.encode!(%{ok: true, model: model, scores: scores}))

  {:error, error} ->
    class = error.__struct__ |> Module.split() |> List.last()
    IO.puts(Jason.encode!(%{ok: false, class: class, code: error.code, status: error.status}))
end
