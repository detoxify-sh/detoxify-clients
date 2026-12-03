<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

/** The request was not valid (`invalid_request`), or the text too long (`payload_too_large`). */
class InvalidRequestException extends DetoxifyException
{
}
