<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/** Too many requests in a short time. Retried automatically first. */
class RateLimitException extends DetoxifyException
{
}
