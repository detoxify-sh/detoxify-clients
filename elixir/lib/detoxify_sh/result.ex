defmodule DetoxifySh.Scores do
  @moduledoc "Probabilities from 0 to 1 that the text is each of these."
  @enforce_keys [:toxicity, :severe_toxicity, :obscene, :threat, :insult, :identity_attack]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          toxicity: float(),
          severe_toxicity: float(),
          obscene: float(),
          threat: float(),
          insult: float(),
          identity_attack: float()
        }

  @doc false
  def fields, do: @enforce_keys
end

defmodule DetoxifySh.Result do
  @moduledoc "What `DetoxifySh.analyze/2` returns, and `DetoxifySh.analyze_segments/2` for each segment: the model that produced the scores, and the scores."
  @enforce_keys [:model, :scores]
  defstruct @enforce_keys

  @type t :: %__MODULE__{model: String.t(), scores: DetoxifySh.Scores.t()}
end
