<?php

declare(strict_types=1);

namespace DetoxifySh;

/** Why an asynchronous call could not be scored: one of the API's error codes, and its meaning. */
final class ResultError
{
    public function __construct(
        /** The API's stable error code, such as `analysis_timeout`. */
        public readonly string $code,
        /** For people; it may change. */
        public readonly string $message,
    ) {
    }
}
