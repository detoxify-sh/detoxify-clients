<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/**
 * The allowance is used up: the free plan's month (`quota_exceeded`), the day's calls without a
 * key (`anonymous_quota_exceeded`), or the units a publishable key was given
 * (`publishable_key_exhausted`). $helpUrl says where to get more, when there is somewhere.
 */
class QuotaExceededException extends DetoxifyException
{
}
