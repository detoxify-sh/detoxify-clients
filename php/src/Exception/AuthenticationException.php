<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/**
 * The key was not accepted (`unauthorized`), or a publishable key has expired
 * (`publishable_key_expired`): fetch a new one from your server.
 */
class AuthenticationException extends DetoxifyException
{
}
