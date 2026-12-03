<?php

declare(strict_types=1);

namespace DetoxifySh;

/** Probabilities from 0 to 1 that the text is each of these. */
final class Scores
{
    public function __construct(
        /** `toxicity`: rude, abusive or disrespectful. */
        public readonly float $toxicity,
        /** `severe_toxicity`: intensely hateful, aggressive or abusive. */
        public readonly float $severeToxicity,
        /** `obscene`: swearing, profanity or other vulgar language. */
        public readonly float $obscene,
        /** `threat`: a wish or intent to harm a person or group. */
        public readonly float $threat,
        /** `insult`: demeaning or derogatory towards a person or group. */
        public readonly float $insult,
        /** `identity_attack`: abuse aimed at people for who they are. */
        public readonly float $identityAttack,
    ) {
    }

    /**
     * The scores under the API's own names.
     *
     * @return array{toxicity: float, severe_toxicity: float, obscene: float, threat: float, insult: float, identity_attack: float}
     */
    public function toArray(): array
    {
        return [
            'toxicity' => $this->toxicity,
            'severe_toxicity' => $this->severeToxicity,
            'obscene' => $this->obscene,
            'threat' => $this->threat,
            'insult' => $this->insult,
            'identity_attack' => $this->identityAttack,
        ];
    }
}
