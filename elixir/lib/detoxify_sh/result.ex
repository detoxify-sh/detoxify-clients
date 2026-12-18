defmodule DetoxifySh.Scores do
  @moduledoc """
  Probabilities from 0 to 1 that the text is each of these. Which there are depends on the
  model: the default model (`original`) has the first six, `unbiased` has all seven, and
  another may have only `toxicity`. A score the answer does not have is `nil`.
  """
  @fields [
    :toxicity,
    :severe_toxicity,
    :obscene,
    :threat,
    :insult,
    :identity_attack,
    :sexual_explicit
  ]
  @enforce_keys [:toxicity]
  defstruct @fields

  @type t :: %__MODULE__{
          toxicity: float(),
          severe_toxicity: float() | nil,
          obscene: float() | nil,
          threat: float() | nil,
          insult: float() | nil,
          identity_attack: float() | nil,
          sexual_explicit: float() | nil
        }

  @doc false
  def fields, do: @fields
end

defmodule DetoxifySh.Result do
  @moduledoc "What `DetoxifySh.analyze/2` returns, and `DetoxifySh.analyze_segments/2` for each segment: the model that produced the scores, and the scores."
  @enforce_keys [:model, :scores]
  defstruct @enforce_keys

  @type t :: %__MODULE__{model: String.t(), scores: DetoxifySh.Scores.t()}
end
