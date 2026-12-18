<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * Probabilities from 0 to 1 that the text is each of these. Which there are depends on the
 * model: the default model (`original`) has the first six, `unbiased` has all seven, and
 * another may have only `toxicity`. A score the model does not give is null.
 */
final class Scores
{
    public function __construct(
        /** `toxicity`: rude, abusive or disrespectful. */
        public readonly float $toxicity,
        /** `severe_toxicity`: intensely hateful, aggressive or abusive. */
        public readonly ?float $severeToxicity = null,
        /** `obscene`: swearing, profanity or other vulgar language. */
        public readonly ?float $obscene = null,
        /** `threat`: a wish or intent to harm a person or group. */
        public readonly ?float $threat = null,
        /** `insult`: demeaning or derogatory towards a person or group. */
        public readonly ?float $insult = null,
        /** `identity_attack`: abuse aimed at people for who they are. */
        public readonly ?float $identityAttack = null,
        /** `sexual_explicit`: explicit sexual content. Only some models give it. */
        public readonly ?float $sexualExplicit = null,
    ) {
    }

    /**
     * The scores the model gave, under the API's own names and in its order. One it did not
     * give has no key.
     *
     * @return array{toxicity: float, severe_toxicity?: float, obscene?: float, threat?: float, insult?: float, identity_attack?: float, sexual_explicit?: float}
     */
    public function toArray(): array
    {
        $scores = ['toxicity' => $this->toxicity];
        if ($this->severeToxicity !== null) {
            $scores['severe_toxicity'] = $this->severeToxicity;
        }
        if ($this->obscene !== null) {
            $scores['obscene'] = $this->obscene;
        }
        if ($this->threat !== null) {
            $scores['threat'] = $this->threat;
        }
        if ($this->insult !== null) {
            $scores['insult'] = $this->insult;
        }
        if ($this->identityAttack !== null) {
            $scores['identity_attack'] = $this->identityAttack;
        }
        if ($this->sexualExplicit !== null) {
            $scores['sexual_explicit'] = $this->sexualExplicit;
        }

        return $scores;
    }
}
