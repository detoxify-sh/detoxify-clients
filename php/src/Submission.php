<?php

declare(strict_types=1);

namespace DetoxifySh;

/** What `Client::submit()` answers with: where the result will be. */
final class Submission
{
    public function __construct(
        /** The result's id: what `getResult()` takes, and what a webhook's delivery names. */
        public readonly string $id,
        /** Always `pending`: the text has been taken, not scored. */
        public readonly string $status,
        /** The environment whose webhooks are sent the result. */
        public readonly string $environment,
    ) {
    }
}
