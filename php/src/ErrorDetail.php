<?php

declare(strict_types=1);

namespace DetoxifySh;

/** One problem with one field of a request, on `invalid_request`. */
final class ErrorDetail
{
    public function __construct(
        public readonly string $path,
        public readonly string $message,
    ) {
    }
}
