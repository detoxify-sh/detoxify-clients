<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/** The service could not answer right now. Retried automatically first, except `internal_error`. */
class ServiceUnavailableException extends DetoxifyException
{
}
