<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * What a webhook delivery says happened, as `Webhooks::verifyWebhook()` returns it: a result is
 * ready, or the call could not be scored.
 */
final class WebhookEvent
{
    public function __construct(
        /** This delivery's id, the same on every retry: drop one you have already handled. */
        public readonly string $id,
        /** `analysis.completed` or `analysis.failed`; or a type newer than this client, as sent. */
        public readonly string $type,
        /** When the result was ready, ISO 8601. */
        public readonly string $created,
        /** The environment the call named. */
        public readonly string $environment,
        /** The id the call was answered with (`Submission::$id`). */
        public readonly string $resultId,
        /** The scores, on `analysis.completed`: what `analyze()` would have answered. */
        public readonly ?AnalyzeResult $result = null,
        /** Why, on `analysis.failed`. */
        public readonly ?ResultError $error = null,
    ) {
    }
}
