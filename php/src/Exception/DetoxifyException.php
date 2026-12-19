<?php

declare(strict_types=1);

namespace DetoxifySh\Exception;

use DetoxifySh\ErrorDetail;

/**
 * Anything the API refused, or that went wrong reaching it. Catch this to catch everything the
 * client throws; catch a subclass for one kind of problem.
 *
 * `$code` (the property, not getCode()) is the API's stable error code: a string, so a code
 * newer than this client still arrives; "unexpected_response" when the answer was not the
 * API's; "invalid_configuration" when the client was set up in a way it refuses (an API key in
 * client mode, say), which is found before anything is sent; "invalid_webhook" when
 * `Webhooks::verifyWebhook()` finds a delivery is not genuine; "wait_timeout" when
 * `Client::waitForResult()` ran out of time; null for a network problem. The message is for
 * people and may change: branch on the error code or the class, not on it.
 */
class DetoxifyException extends \RuntimeException
{
    /**
     * @param list<ErrorDetail>|null $details
     */
    public function __construct(
        string $message,
        /** The API's error code, or null for a network problem. */
        public readonly ?string $errorCode,
        /** The HTTP status, or null if no response arrived. */
        public readonly ?int $status,
        /** Per-field problems, on `invalid_request`. */
        public readonly ?array $details = null,
        /** Where a person can resolve it: subscribe, pay, or sign up. */
        public readonly ?string $helpUrl = null,
        /** Seconds the API asked us to wait before trying again, if it said. */
        public readonly ?int $retryAfter = null,
        ?\Throwable $previous = null,
    ) {
        parent::__construct($message, 0, $previous);
    }
}
