<?php

declare(strict_types=1);

namespace DetoxifySh;

/** What the API made of one piece of text: the model that scored it, and the scores. */
final class AnalyzeResult
{
    public function __construct(
        /** The model that produced the scores. */
        public readonly string $model,
        public readonly Scores $scores,
    ) {
    }
}
