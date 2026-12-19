<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * The result of an asynchronous call, as `Client::getResult()` finds it: not scored yet, scored,
 * or failed. Tell them apart by `$status`.
 */
final class AsyncResult
{
    /** Not scored yet: neither `$result` nor `$error`. */
    public const PENDING = 'pending';

    /** Scored: `$result` has the scores. */
    public const COMPLETED = 'completed';

    /** It could not be scored: `$error` says why. */
    public const FAILED = 'failed';

    public function __construct(
        /** The result's id, as `submit()` answered with it. */
        public readonly string $id,
        /** `pending`, `completed` or `failed`. */
        public readonly string $status,
        /** When completed: what `analyze()` would have answered. Otherwise null. */
        public readonly ?AnalyzeResult $result = null,
        /** When failed: why it could not be scored. Otherwise null. */
        public readonly ?ResultError $error = null,
    ) {
    }
}
