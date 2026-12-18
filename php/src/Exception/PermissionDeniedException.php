<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/**
 * The key is genuine and may not be used this way: a publishable key from an origin or device
 * it is not locked to, or used for anything but analyzing (`key_not_allowed`); or a model the
 * account's plan does not include (`model_not_allowed`, with `$helpUrl`).
 */
class PermissionDeniedException extends DetoxifyException
{
}
