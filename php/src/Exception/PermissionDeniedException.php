<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/**
 * The key is genuine and may not be used this way: a publishable key from an origin or device
 * it is not locked to, or used for anything but analyzing (`key_not_allowed`). Or the account's
 * plan does not have what was asked for: a model (`model_not_allowed`), or an asynchronous call
 * (`plan_required`). `$helpUrl` says where to get it.
 */
class PermissionDeniedException extends DetoxifyException
{
}
