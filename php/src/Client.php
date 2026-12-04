<?php

declare(strict_types=1);

namespace DetoxifySh;

use DetoxifySh\Exception\AccountSuspendedException;
use DetoxifySh\Exception\AuthenticationException;
use DetoxifySh\Exception\DetoxifyException;
use DetoxifySh\Exception\InvalidRequestException;
use DetoxifySh\Exception\NetworkException;
use DetoxifySh\Exception\QuotaExceededException;
use DetoxifySh\Exception\RateLimitException;
use DetoxifySh\Exception\ServiceUnavailableException;

/**
 * The Detoxify API.
 *
 *     $detoxify = new \DetoxifySh\Client(); // reads DETOXIFY_API_KEY
 *     $result = $detoxify->analyze('You are a wonderful person');
 *     $result->scores->toxicity;
 *
 * Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
 * network failures) are retried, waiting as the API asks or backing off. A call the API served
 * but whose answer was lost on the way back is charged again when retried.
 *
 * Results are kept in memory, so analyzing the same text again neither calls the API nor is
 * charged: by default 1000 of them, each for six hours. Errors are never kept.
 */
final class Client
{
    /** This library's version, sent in its User-Agent: the one in the repository's VERSION. */
    public const VERSION = '1.0.1';

    public const DEFAULT_BASE_URL = 'https://api.detoxify.sh';

    /**
     * The longest text the API takes in one request, in UTF-16 code units: a character beyond
     * U+FFFF (most emoji) counts 2. `Segments::length()` counts a string this way.
     */
    public const MAX_TEXT_LENGTH = 20_000;

    /** The default for `$apiKey`: read DETOXIFY_API_KEY. */
    public const FROM_ENVIRONMENT = "\0detoxify:from-environment";

    /** Codes that may succeed if the same call is made again. */
    private const RETRIED_CODES = [
        'rate_limited', 'overloaded', 'auth_unavailable', 'metering_unavailable',
        'analysis_failed', 'analysis_timeout',
    ];

    private const SCORE_FIELDS = [
        'toxicity', 'severe_toxicity', 'obscene', 'threat', 'insult', 'identity_attack',
    ];

    private const ERROR_CLASSES = [
        'invalid_request' => InvalidRequestException::class,
        'payload_too_large' => InvalidRequestException::class,
        'unauthorized' => AuthenticationException::class,
        'quota_exceeded' => QuotaExceededException::class,
        'anonymous_quota_exceeded' => QuotaExceededException::class,
        'account_suspended' => AccountSuspendedException::class,
        'rate_limited' => RateLimitException::class,
        'internal_error' => ServiceUnavailableException::class,
        'analysis_failed' => ServiceUnavailableException::class,
        'overloaded' => ServiceUnavailableException::class,
        'auth_unavailable' => ServiceUnavailableException::class,
        'metering_unavailable' => ServiceUnavailableException::class,
        'analysis_timeout' => ServiceUnavailableException::class,
    ];

    /** The longest wait a Retry-After can ask for; a longer one is waited this long. */
    private const MAX_RETRY_AFTER_SECONDS = 60;

    public readonly string $baseUrl;
    private readonly ?string $apiKey;
    /** @var \Closure(float): void */
    private readonly \Closure $sleep;
    private readonly ?LruCache $cache;

    /**
     * @param string|null $apiKey Your API key (`dtx_…`). Defaults to DETOXIFY_API_KEY; null
     *     calls without a key, with the small anonymous allowance.
     * @param float $timeout Seconds one attempt may take.
     * @param CacheOptions|false|null $cache How many results to keep, and for how long; false
     *     or null keeps none.
     * @param bool $splitLongTexts Sends a text longer than the API takes in one request
     *     (`MAX_TEXT_LENGTH`) as several, cut between sentences where it can be. Each segment
     *     is a request of its own, and is charged as one. With false a long text is sent whole
     *     and the API refuses it (`InvalidRequestException`).
     * @param (callable(float): void)|null $sleep How to wait before a retry, given seconds.
     *     For tests; the default waits.
     */
    public function __construct(
        ?string $apiKey = self::FROM_ENVIRONMENT,
        string $baseUrl = self::DEFAULT_BASE_URL,
        public readonly float $timeout = 30.0,
        public readonly int $maxRetries = 2,
        CacheOptions|false|null $cache = new CacheOptions(),
        ?callable $sleep = null,
        public readonly bool $splitLongTexts = true,
    ) {
        if ($apiKey === self::FROM_ENVIRONMENT) {
            $fromEnvironment = getenv('DETOXIFY_API_KEY');
            $apiKey = is_string($fromEnvironment) ? $fromEnvironment : null;
        }
        $this->apiKey = $apiKey === null || $apiKey === '' ? null : $apiKey;
        $this->baseUrl = rtrim($baseUrl, '/');
        $this->sleep = $sleep !== null
            ? \Closure::fromCallable($sleep)
            : static function (float $seconds): void {
                usleep((int) round($seconds * 1_000_000));
            };
        $this->cache = $cache instanceof CacheOptions ? new LruCache($cache) : null;
    }

    /** @return array<string, string> */
    public function __debugInfo(): array
    {
        return ['baseUrl' => $this->baseUrl];
    }

    /**
     * Scores one piece of text.
     *
     * A text too long for one request is sent in segments (see `$splitLongTexts`), and each
     * score is the highest among them: a text is as toxic as its worst part. Use
     * `analyzeSegments()` for each segment's own scores.
     *
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if the text is not valid UTF-8
     */
    public function analyze(string $text): AnalyzeResult
    {
        $results = $this->analyzeSegments($text);
        $first = $results[0];
        if (count($results) === 1) {
            return $first;
        }

        // Results cannot be changed, so the highest scores go into a new one.
        $highest = [];
        foreach (self::SCORE_FIELDS as $field) {
            $highest[] = max(array_map(
                static fn (AnalyzeResult $result): float => $result->scores->toArray()[$field],
                $results,
            ));
        }

        return new AnalyzeResult($first->model, new Scores(...$highest));
    }

    /**
     * Scores a text segment by segment: one result for each segment it was sent in, in order.
     * Always a list, of one result when the text fits in one request (or `$splitLongTexts` is
     * off). Segments are sent one after another; the first error is thrown and nothing more
     * is sent.
     *
     * @return non-empty-list<AnalyzeResult>
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if the text is not valid UTF-8
     */
    public function analyzeSegments(string $text): array
    {
        // Checked for the whole text first: cutting assumes UTF-8, and no segment should be
        // sent, and charged, for a text that is then refused.
        if (preg_match('//u', $text) !== 1) {
            throw new \InvalidArgumentException('analyze() takes text encoded as UTF-8.');
        }
        $results = [];
        foreach ($this->splitLongTexts ? Segments::of($text) : [$text] as $segment) {
            $results[] = $this->analyzeOne($segment);
        }
        // Segments::of() never returns an empty list; this says so to static analysis.
        assert($results !== []);

        return $results;
    }

    /** One request's worth of text: from the cache, or from the API with retries. */
    private function analyzeOne(string $text): AnalyzeResult
    {
        try {
            $body = json_encode(['text' => $text], JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new \InvalidArgumentException('analyze() takes text encoded as UTF-8.', 0, $e);
        }
        $cached = $this->cache?->get($text);
        if ($cached !== null) {
            return $cached;
        }

        for ($retry = 0; ; $retry++) {
            $outcome = $this->attempt($body);
            if ($outcome instanceof AnalyzeResult) {
                $this->cache?->set($text, $outcome);
                return $outcome;
            }
            [$error, $retried] = $outcome;
            if (!$retried || $retry >= $this->maxRetries) {
                throw $error;
            }
            ($this->sleep)($this->delay($error, $retry));
        }
    }

    /** @return AnalyzeResult|array{DetoxifyException, bool} The result, or the error and whether to retry it. */
    private function attempt(string $body): AnalyzeResult|array
    {
        $retryAfterHeader = null;
        $curl = curl_init($this->baseUrl . '/v1/analyze');
        $headers = [
            'Accept: application/json',
            'Content-Type: application/json',
            'User-Agent: detoxify-sh-php/' . self::VERSION . ' (php/' . PHP_VERSION . ')',
        ];
        if ($this->apiKey !== null) {
            $headers[] = 'Authorization: Bearer ' . $this->apiKey;
        }
        curl_setopt_array($curl, [
            CURLOPT_POST => true,
            CURLOPT_POSTFIELDS => $body,
            CURLOPT_HTTPHEADER => $headers,
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_TIMEOUT_MS => (int) round($this->timeout * 1000),
            CURLOPT_CONNECTTIMEOUT_MS => (int) round($this->timeout * 1000),
            CURLOPT_HEADERFUNCTION => static function ($handle, string $line) use (&$retryAfterHeader): int {
                if (stripos($line, 'retry-after:') === 0) {
                    $retryAfterHeader = trim(substr($line, strlen('retry-after:')));
                }
                return strlen($line);
            },
        ]);
        $content = curl_exec($curl);
        $failure = curl_errno($curl);
        $status = (int) curl_getinfo($curl, CURLINFO_RESPONSE_CODE);

        if ($failure !== 0 || !is_string($content)) {
            $timedOut = $failure === CURLE_OPERATION_TIMEDOUT;
            return [new NetworkException(
                $timedOut
                    ? sprintf('The API did not answer within %s s.', $this->timeout)
                    : 'The API could not be reached.',
                null,
                null,
            ), true];
        }

        return self::interpret($status, $retryAfterHeader, $content);
    }

    private function delay(DetoxifyException $error, int $retry): float
    {
        if ($error->retryAfter !== null) {
            return (float) min($error->retryAfter, self::MAX_RETRY_AFTER_SECONDS);
        }

        return 0.5 * (2 ** $retry) * (0.5 + mt_rand() / mt_getrandmax());
    }

    /**
     * What one response means: the result, or the error and whether to retry it.
     *
     * @return AnalyzeResult|array{DetoxifyException, bool}
     */
    private static function interpret(int $status, ?string $retryAfterHeader, string $content): AnalyzeResult|array
    {
        $retryAfter = self::parseRetryAfter($retryAfterHeader);
        $data = json_decode($content, true);

        if ($status === 200) {
            $result = self::readResult($data);
            return $result ?? [self::unexpected($status, $retryAfter), false];
        }

        $error = is_array($data) ? ($data['error'] ?? null) : null;
        if (!is_array($error) || !is_string($error['code'] ?? null) || !is_string($error['message'] ?? null)) {
            return [self::unexpected($status, $retryAfter), $status >= 502 && $status <= 504];
        }

        $code = $error['code'];
        $class = self::ERROR_CLASSES[$code] ?? DetoxifyException::class;
        $details = null;
        if (is_array($error['details'] ?? null)) {
            $details = [];
            foreach ($error['details'] as $detail) {
                if (is_array($detail)) {
                    $details[] = new ErrorDetail(
                        self::text($detail['path'] ?? ''),
                        self::text($detail['message'] ?? ''),
                    );
                }
            }
        }
        $helpUrl = $error['help_url'] ?? null;

        return [
            new $class($error['message'], $code, $status, $details, is_string($helpUrl) ? $helpUrl : null, $retryAfter),
            in_array($code, self::RETRIED_CODES, true),
        ];
    }

    private static function text(mixed $value): string
    {
        return is_scalar($value) ? (string) $value : '';
    }

    private static function readResult(mixed $data): ?AnalyzeResult
    {
        if (!is_array($data) || !is_string($data['model'] ?? null) || !is_array($data['scores'] ?? null)) {
            return null;
        }
        $values = [];
        foreach (self::SCORE_FIELDS as $field) {
            $value = $data['scores'][$field] ?? null;
            if (!is_int($value) && !is_float($value)) {
                return null;
            }
            $values[] = (float) $value;
        }

        return new AnalyzeResult($data['model'], new Scores(...$values));
    }

    private static function unexpected(int $status, ?int $retryAfter): DetoxifyException
    {
        return new DetoxifyException(
            sprintf('The API answered with an unexpected response (HTTP %d).', $status),
            'unexpected_response',
            $status,
            null,
            null,
            $retryAfter,
        );
    }

    /** Retry-After in seconds, from either form it may take (seconds, or an HTTP date). */
    public static function parseRetryAfter(?string $value): ?int
    {
        if ($value === null || trim($value) === '') {
            return null;
        }
        if (ctype_digit(trim($value))) {
            return (int) trim($value);
        }
        $at = strtotime($value);

        return $at === false ? null : max(0, $at - time());
    }
}
