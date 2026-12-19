<?php

declare(strict_types=1);

namespace DetoxifySh;

use DetoxifySh\Exception\DetoxifyException;

/**
 * What an asynchronous call needs that is not a request: the id a text's result has, and
 * checking that a webhook delivery is genuine. Neither needs a client, a key or a mode.
 *
 *     $event = \DetoxifySh\Webhooks::verifyWebhook($secret, getallheaders(), file_get_contents('php://input'));
 */
final class Webhooks
{
    /** How far a delivery's timestamp may be from now unless told otherwise, in seconds. */
    public const DEFAULT_TOLERANCE_SECONDS = 300;

    /**
     * The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
     * here and not left to `\s` or `trim()`, so that it is the same list every client carries.
     */
    private const WHITESPACE = [
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004,
        0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
        0xFEFF,
    ];

    /** The model the API scores with when a call names none. */
    private const DEFAULT_MODEL = 'detoxify';

    private function __construct()
    {
    }

    /**
     * The id the result of scoring `$text` with `$model` has: what `Client::submit()` answers
     * with for them, computed here without a request. With it you can tell which text a
     * webhook's delivery is about without keeping the ids you were given.
     *
     * It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
     * cleans it. No model named is the default model (`detoxify`).
     *
     * @throws \InvalidArgumentException if the text is not valid UTF-8
     */
    public static function resultId(string $text, ?string $model = null): string
    {
        return hash('sha256', ($model ?? self::DEFAULT_MODEL) . "\0" . self::cleaned($text));
    }

    /**
     * Checks that a request to your webhook came from us, and returns what it says.
     *
     * Throws a `DetoxifyException` with `$errorCode` `invalid_webhook` if the signature is not
     * ours, the delivery is older than the tolerance (someone sending an old one again), or the
     * body is not an event. Answer those with a 400, and anything this returns with a 2xx.
     *
     * @param string $secret The webhook's secret (`whsec_…`), as the console showed it.
     * @param array<array-key, mixed> $headers The request's headers by name, in any case, each
     *     a string or a list of strings: `getallheaders()`, PSR-7's `getHeaders()`, or
     *     Symfony's and Laravel's `$request->headers->all()`.
     * @param string $body The request's body exactly as it arrived, before any JSON parsing: a
     *     body parsed and written out again is not the body that was signed.
     * @param int|float $tolerance How far the delivery's timestamp may be from now, in seconds.
     * @param int|float|null $now The present time, in seconds since 1970. For tests; the
     *     default is the clock.
     * @throws DetoxifyException with `invalid_webhook`; or `invalid_configuration` for no secret
     */
    public static function verifyWebhook(
        #[\SensitiveParameter]
        string $secret,
        array $headers,
        string $body,
        int|float $tolerance = self::DEFAULT_TOLERANCE_SECONDS,
        int|float|null $now = null,
    ): WebhookEvent {
        if ($secret === '') {
            throw new DetoxifyException(
                "verifyWebhook() needs the webhook's secret (whsec_…).",
                'invalid_configuration',
                null,
            );
        }

        $id = self::header($headers, 'webhook-id');
        $timestamp = self::header($headers, 'webhook-timestamp');
        $signature = self::header($headers, 'webhook-signature');
        if ($id === null || $timestamp === null || $signature === null) {
            throw self::invalid('a webhook-id, webhook-timestamp or webhook-signature header is missing');
        }
        // \z and not $, which would let a line feed after the digits through.
        if (preg_match('/\A[0-9]+\z/', $timestamp) !== 1) {
            throw self::invalid('its timestamp is not a whole number');
        }
        // As a float: digits beyond what an integer holds are then only very far from now.
        if (abs(($now ?? time()) - (float) $timestamp) > $tolerance) {
            throw self::invalid('its timestamp is too far from now');
        }

        $expected = 'v1=' . hash_hmac('sha256', "{$id}.{$timestamp}.{$body}", $secret);
        $genuine = false;
        $versioned = false;
        // Every entry is compared, and each in constant time, so the time taken says nothing of
        // which entry matched or where one differed.
        foreach (explode(' ', $signature) as $entry) {
            if (!str_starts_with($entry, 'v1=')) {
                continue;
            }
            $versioned = true;
            if (hash_equals($expected, $entry)) {
                $genuine = true;
            }
        }
        if (!$versioned) {
            throw self::invalid('its signature header has no v1 signature');
        }
        if (!$genuine) {
            throw self::invalid('its signature does not match');
        }

        return self::readEvent($body) ?? throw self::invalid('its body is not an event');
    }

    /**
     * A text as the API cleans it before it measures, scores or names it: no whitespace at
     * either end, and each run of whitespace inside as one space.
     */
    private static function cleaned(string $text): string
    {
        // A run of the listed code points, and of nothing else: [\x{9}\x{A}…\x{FEFF}]+
        $run = '/[' . implode('', array_map(
            static fn (int $codePoint): string => sprintf('\x{%X}', $codePoint),
            self::WHITESPACE,
        )) . ']+/u';
        $spaced = preg_replace($run, ' ', $text);
        if ($spaced === null) {
            throw new \InvalidArgumentException('resultId() takes text encoded as UTF-8.');
        }
        // Each run is now one space, so there is at most one to take from each end.
        if (str_starts_with($spaced, ' ')) {
            $spaced = substr($spaced, 1);
        }

        return str_ends_with($spaced, ' ') ? substr($spaced, 0, -1) : $spaced;
    }

    /**
     * One header's value, its name matched whatever its case; the first, where a name has a list.
     *
     * @param array<array-key, mixed> $headers
     */
    private static function header(array $headers, string $name): ?string
    {
        foreach ($headers as $given => $value) {
            if (strtolower((string) $given) !== $name) {
                continue;
            }
            $one = is_array($value) ? reset($value) : $value;
            if (is_string($one)) {
                return $one;
            }
        }

        return null;
    }

    /** The event a delivery's body holds, or null when it is not one. */
    private static function readEvent(string $body): ?WebhookEvent
    {
        // Decoded twice: only as objects can {} be told from [], and the rest reads arrays.
        if (!json_decode($body) instanceof \stdClass) {
            return null;
        }
        $data = json_decode($body, true);
        if (
            !is_array($data)
            || !is_string($data['id'] ?? null)
            || !is_string($data['type'] ?? null)
            || !is_string($data['created'] ?? null)
            || !is_string($data['environment'] ?? null)
            || !is_string($data['result_id'] ?? null)
        ) {
            return null;
        }

        return new WebhookEvent(
            $data['id'],
            $data['type'],
            $data['created'],
            $data['environment'],
            $data['result_id'],
            Client::readResult($data['result'] ?? null),
            Client::readResultError($data['error'] ?? null),
        );
    }

    private static function invalid(string $message): DetoxifyException
    {
        return new DetoxifyException(
            "This is not a genuine webhook delivery: {$message}.",
            'invalid_webhook',
            null,
        );
    }
}
