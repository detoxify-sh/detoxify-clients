<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/**
 * The key is genuine and may not be used this way (`key_not_allowed`): a publishable key from an
 * origin or device it is not locked to, or used for anything but analyzing.
 */
class PermissionDeniedException extends DetoxifyException
{
}
