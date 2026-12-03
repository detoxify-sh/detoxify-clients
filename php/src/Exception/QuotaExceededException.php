<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/** The allowance is used up: the free plan's month, or the day's calls without a key. See $helpUrl. */
class QuotaExceededException extends DetoxifyException
{
}
