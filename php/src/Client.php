<?php

declare(strict_types=1);

namespace DetoxifySh;

use DetoxifySh\Exception\AccountSuspendedException;
use DetoxifySh\Exception\AuthenticationException;
use DetoxifySh\Exception\DetoxifyException;
use DetoxifySh\Exception\InvalidRequestException;
use DetoxifySh\Exception\NetworkException;
use DetoxifySh\Exception\PermissionDeniedException;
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
 * charged: by default 1000 of them, each for six hours. Errors are never kept. Given a
 * `CacheStore` as `cache` (Redis, a database table), results are kept there instead, and shared
 * by every process that uses it.
 *
 * `submit()` hands a text over to be scored later, for your webhooks to be told of or for
 * `getResult()` and `waitForResult()` to fetch; `Webhooks` checks a delivery.
 *
 * An API key must never reach a browser or an app. Mint a short-lived publishable key for one
 * with `createPublishableKey()`, and send it that. A PHP program that itself runs on someone
 * else's device takes such a key as `publishableKey`, which puts the client in client mode.
 */
final class Client
{
    /** This library's version, sent in its User-Agent: the one in the repository's VERSION. */
    public const VERSION = '2.1.1';

    public const DEFAULT_BASE_URL = 'https://api.detoxify.sh';

    /**
     * The longest text the API takes in one request when no model is named, in UTF-16 code
     * units: a character beyond U+FFFF (most emoji) counts 2. `Segments::length()` counts a
     * string this way.
     */
    public const MAX_TEXT_LENGTH = 12_000;

    /** The longest text each model takes. A model that costs more to run takes less at once. */
    public const MAX_TEXT_LENGTHS = [
        'original' => self::MAX_TEXT_LENGTH,
        'unbiased' => 2_000,
        'multilingual' => 12_000,
        'textdetox' => 1_500,
        'granite' => 12_000,
    ];

    /** The default for `$apiKey`: read DETOXIFY_API_KEY. */
    public const FROM_ENVIRONMENT = "\0detoxify:from-environment";

    /** The `$mode` of a client given no publishable key: on your server, with your API key. */
    public const MODE_SERVER = 'server';

    /**
     * The `$mode` for a program on a device you do not control, where an API key must never
     * be: it takes a publishable key your server minted.
     */
    public const MODE_CLIENT = 'client';

    private const API_KEY_PREFIX = 'dtx_';
    private const PUBLISHABLE_KEY_PREFIX = 'dtxp_';

    /** Codes that may succeed if the same call is made again. */
    private const RETRIED_CODES = [
        'rate_limited', 'overloaded', 'auth_unavailable', 'metering_unavailable',
        'analysis_failed', 'analysis_timeout',
    ];

    private const SCORE_FIELDS = [
        'toxicity', 'severe_toxicity', 'obscene', 'threat', 'insult', 'identity_attack',
        'sexual_explicit',
    ];

    /** The model the API scores with when a request names none, so the two are one to a cache. */
    private const DEFAULT_MODEL = 'original';

    private const ERROR_CLASSES = [
        'invalid_request' => InvalidRequestException::class,
        'payload_too_large' => InvalidRequestException::class,
        'unauthorized' => AuthenticationException::class,
        'publishable_key_expired' => AuthenticationException::class,
        'key_not_allowed' => PermissionDeniedException::class,
        'model_not_allowed' => PermissionDeniedException::class,
        'plan_required' => PermissionDeniedException::class,
        'publishable_key_exhausted' => QuotaExceededException::class,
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

    /** What every key in a store starts with. The version is here, so a later format is never read as this one. */
    public const CACHE_KEY_PREFIX = 'detoxify:v4:';

    /** How long a store is asked to keep a result: six hours, in seconds. */
    public const CACHE_TTL_SECONDS = 21600;

    /** The default for `$cacheTimeout`, in seconds. */
    public const DEFAULT_CACHE_TIMEOUT = 0.25;

    /** The longest wait a Retry-After can ask for; a longer one is waited this long. */
    private const MAX_RETRY_AFTER_SECONDS = 60;

    /** How long `waitForResult()` waits for a result unless told otherwise, in seconds. */
    public const DEFAULT_WAIT_TIMEOUT = 60.0;

    /** The waits between `waitForResult()`'s asks: half a second, doubling, never over five. */
    private const FIRST_WAIT_SECONDS = 0.5;
    private const LONGEST_WAIT_SECONDS = 5.0;

    public readonly string $baseUrl;
    /** `'server'` or `'client'`: as given, else worked out from the keys given. */
    public readonly string $mode;
    /** The model calls are scored with unless they name one; null for the API's default. */
    public readonly ?string $model;
    private readonly ?string $apiKey;
    /** Client mode: the key in use. Replaced when it expires, if there is a way to fetch another. */
    private ?string $publishableKey = null;
    /** @var (\Closure(): mixed)|null Client mode: how to get a publishable key. */
    private readonly ?\Closure $keyFunction;
    /** @var \Closure(float): void */
    private readonly \Closure $sleep;
    private readonly ?LruCache $cache;
    private readonly ?CacheStore $store;
    /** @var (\Closure(\Throwable, string): mixed)|null */
    private readonly ?\Closure $onCacheError;

    /**
     * @param string|null $apiKey Server mode. Your API key (`dtx_…`). Defaults to
     *     DETOXIFY_API_KEY; null calls without a key, with the small anonymous allowance.
     * @param float $timeout Seconds one attempt may take.
     * @param CacheOptions|CacheStore|false|null $cache How many results to keep in memory, and
     *     for how long; or a store to keep them in instead (`Cache\RedisStore`,
     *     `Cache\SqlStore`, `Cache\Psr16Store`, or your own); false or null keeps none.
     * @param bool $splitLongTexts Sends a text longer than the model takes in one request
     *     (`MAX_TEXT_LENGTHS`) as several, cut between sentences where it can be. Each segment
     *     is a request of its own, and is charged as one. With false a long text is sent whole
     *     and the API refuses it (`InvalidRequestException`).
     * @param (callable(float): void)|null $sleep How to wait before a retry, given seconds.
     *     For tests; the default waits.
     * @param string|null $mode `'server'` or `'client'`. Left out, a client given a
     *     `$publishableKey` is in client mode and any other in server mode; say it to have it
     *     otherwise. In client mode the client never reads DETOXIFY_API_KEY, refuses an API key
     *     and cannot mint: it is for a program on a device you do not control, which must hold
     *     only a publishable key.
     * @param string|(\Closure(): string)|null $publishableKey Client mode. A publishable key
     *     (`dtxp_…`) from your server, or a function that fetches one; with a function the
     *     client replaces an expired key by itself. With neither, calls are anonymous. A string
     *     is always a key, never a function's name: wrap a callable with `$callable(...)`.
     * @param float $cacheTimeout Seconds one read or write of a store should take. PHP cannot
     *     abandon a call that blocks, so this does not cut one short: a call that took longer
     *     is reported to `$onCacheError`. Set your connection's own timeout to bound the wait.
     * @param (callable(\Throwable, string): mixed)|null $onCacheError Hears of each failure of
     *     a store, with `'get'` or `'set'`. A store never fails a call: a failed read is a
     *     miss, and a failed write is dropped.
     * @param string|null $model The model to score with, for every call that does not name one
     *     itself: `textdetox`, say, which reads many languages, returns only `toxicity`, needs a
     *     paid plan and costs more units. Default: none, which is the API's default model
     *     (`original`).
     * @throws DetoxifyException with `invalid_configuration` for a key where it must not be
     */
    public function __construct(
        #[\SensitiveParameter]
        ?string $apiKey = self::FROM_ENVIRONMENT,
        string $baseUrl = self::DEFAULT_BASE_URL,
        public readonly float $timeout = 30.0,
        public readonly int $maxRetries = 2,
        CacheOptions|CacheStore|false|null $cache = new CacheOptions(),
        ?callable $sleep = null,
        public readonly bool $splitLongTexts = true,
        ?string $mode = null,
        #[\SensitiveParameter]
        string|\Closure|null $publishableKey = null,
        public readonly float $cacheTimeout = self::DEFAULT_CACHE_TIMEOUT,
        ?callable $onCacheError = null,
        ?string $model = null,
    ) {
        // A publishable key says where the client is: nobody need say it twice.
        $mode ??= $publishableKey !== null && $publishableKey !== '' ? self::MODE_CLIENT : self::MODE_SERVER;
        $this->mode = $mode;
        if ($mode === self::MODE_CLIENT) {
            // The environment is not read at all: on a device it is not ours to trust, and a
            // server's variable that reached it by mistake must not be sent anywhere.
            if ($apiKey !== self::FROM_ENVIRONMENT && $apiKey !== null && $apiKey !== '') {
                throw self::configuration(
                    'An API key must not be used in client mode: anyone using the app could read it. '
                    . 'Mint a publishable key on your server (createPublishableKey) and pass it as publishableKey.',
                );
            }
            $this->apiKey = null;
            $this->keyFunction = $publishableKey instanceof \Closure ? $publishableKey : null;
            $this->publishableKey = is_string($publishableKey)
                ? self::checkedPublishableKey($publishableKey)
                : null;
        } elseif ($mode === self::MODE_SERVER) {
            if ($apiKey === self::FROM_ENVIRONMENT) {
                $fromEnvironment = getenv('DETOXIFY_API_KEY');
                $apiKey = is_string($fromEnvironment) ? $fromEnvironment : null;
            }
            if ($apiKey !== null && str_starts_with($apiKey, self::PUBLISHABLE_KEY_PREFIX)) {
                throw self::configuration(
                    'A publishable key is for client mode: pass it as publishableKey.',
                );
            }
            if ($publishableKey !== null && $publishableKey !== '') {
                throw self::configuration("publishableKey is for client mode: leave mode out, or set mode: 'client'.");
            }
            $this->apiKey = $apiKey === null || $apiKey === '' ? null : $apiKey;
            $this->keyFunction = null;
        } else {
            throw self::configuration("mode must be 'server' or 'client'.");
        }
        $this->model = self::checkedModel($model);
        $this->baseUrl = rtrim($baseUrl, '/');
        $this->sleep = $sleep !== null
            ? \Closure::fromCallable($sleep)
            : static function (float $seconds): void {
                usleep((int) round($seconds * 1_000_000));
            };
        $this->cache = $cache instanceof CacheOptions ? new LruCache($cache) : null;
        $this->store = $cache instanceof CacheStore ? $cache : null;
        if (!($cacheTimeout > 0)) {
            throw new \InvalidArgumentException('cacheTimeout must be more than 0.');
        }
        $this->onCacheError = $onCacheError !== null ? \Closure::fromCallable($onCacheError) : null;
    }

    /** @return array<string, string> */
    public function __debugInfo(): array
    {
        return ['baseUrl' => $this->baseUrl, 'mode' => $this->mode];
    }

    /**
     * Server mode. Mints a publishable key for a browser or device to call the API with, so
     * your API key never leaves your server. Send its `$key` to the client. Its calls count
     * against your account exactly as your own do. Minting is free, is retried like any call,
     * and is never cached.
     *
     * @param int|null $expiresIn Seconds until the key expires, 60 to 86400. The API's default
     *     is 3600.
     * @param array<string>|null $allowedOrigins Origins the key may be used from, such as
     *     `https://app.example.com` or `https://*.example.com`. Browsers enforce this; a
     *     program can send any origin, so also keep the key short-lived or capped.
     * @param string|null $deviceKey Locks the key to one device: the thumbprint of the device
     *     key the app made, as the app sent it to you.
     * @param int|null $maxUnits The most units the key may use in its life.
     * @param string|null $label Your own name for whoever the key is for, shown beside its
     *     usage. No personal data.
     * @throws DetoxifyException or one of its subclasses
     */
    public function createPublishableKey(
        ?int $expiresIn = null,
        ?array $allowedOrigins = null,
        ?string $deviceKey = null,
        ?int $maxUnits = null,
        ?string $label = null,
    ): PublishableKey {
        if ($this->mode !== self::MODE_SERVER) {
            throw self::configuration('A client in client mode cannot mint publishable keys: do it on your server.');
        }
        if ($this->apiKey === null) {
            throw self::configuration('Minting a publishable key needs your API key.');
        }

        // Only what was asked for is sent, so the API's own defaults apply to the rest.
        $body = array_filter([
            'expires_in' => $expiresIn,
            // Always a JSON list, whatever keys the array came with.
            'allowed_origins' => $allowedOrigins === null ? null : array_values($allowedOrigins),
            'device_key' => $deviceKey,
            'max_units' => $maxUnits,
            'label' => $label,
        ], static fn (mixed $value): bool => $value !== null);

        try {
            // Cast to an object: with nothing asked for the body must be {}, not [].
            $json = json_encode((object) $body, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new \InvalidArgumentException('createPublishableKey() takes text encoded as UTF-8.', 0, $e);
        }

        return $this->call('POST', '/v1/publishable-keys', $json, 200, self::readPublishableKey(...));
    }

    /**
     * Server mode. Hands a text over to be scored later, and returns at once with the id its
     * result will have. When it is scored, the webhooks of `$environment` are each sent the
     * result (check a delivery with `Webhooks::verifyWebhook()`); `getResult()` and
     * `waitForResult()` fetch it by the id. Needs a paid plan. Costs what `analyze()` costs,
     * once it is scored.
     *
     * The text is sent whole: one longer than the model takes is refused by the API
     * (`InvalidRequestException`). Use `submitLarge()` for those. Nothing is read from or kept
     * in the cache.
     *
     * @param string $environment One of your account's environments (`production`, say): the
     *     webhooks you gave that environment in the console are the ones sent the result.
     * @param string|null $model The model to score this text with, in place of the client's.
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if no environment is named, or the text is not valid UTF-8
     */
    public function submit(string $text, string $environment, ?string $model = null): Submission
    {
        return $this->submitOne($text, $environment, $this->submitting($text, $environment, $model));
    }

    /**
     * `submit()` for a text of any length: a text longer than the model takes is sent in
     * segments, cut as `analyze()` cuts it, and each segment is a submission of its own, with
     * its own id and its own delivery. One submission per segment, in order; always a list.
     *
     * Segments are sent one after another. The first error is thrown and nothing more is sent,
     * but the segments already taken stay taken: they are scored, charged and delivered.
     *
     * @param string $environment One of your account's environments, as for `submit()`.
     * @param string|null $model The model to score this text with, in place of the client's.
     * @return non-empty-list<Submission>
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if no environment is named, or the text is not valid UTF-8
     */
    public function submitLarge(string $text, string $environment, ?string $model = null): array
    {
        $model = $this->submitting($text, $environment, $model);
        $submissions = [];
        // Whatever splitLongTexts says: that option is analyze's.
        foreach (Segments::of($text, self::maxTextLengthOf($model)) as $segment) {
            $submissions[] = $this->submitOne($segment, $environment, $model);
        }
        // Segments::of() never returns an empty list; this says so to static analysis.
        assert($submissions !== []);

        return $submissions;
    }

    /**
     * Server mode. The result of an asynchronous call, by the id `submit()` answered with:
     * `pending`, `completed` with the scores, or `failed` with why. A failed result is
     * returned, not thrown. An id that is not yours, or is no longer kept (three days after
     * your last call for it), throws a `DetoxifyException` with `$errorCode` `not_found`. Free.
     *
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if the id is empty
     */
    public function getResult(string $id): AsyncResult
    {
        $this->serverOnly('fetch a result');
        if ($id === '') {
            throw new \InvalidArgumentException("getResult() takes the result's id.");
        }

        return $this->call('GET', '/v1/results/' . self::pathSegment($id), null, 200, self::readAsyncResult(...));
    }

    /**
     * Server mode. Asks for a result until it is no longer pending, and returns it: `completed`
     * or `failed`. It asks at once, then after half a second, then after twice as long each
     * time up to five seconds. If the waits would add up to more than `$timeout`, it throws a
     * `DetoxifyException` with `$errorCode` `wait_timeout`: the result may still come, so ask
     * again later or rely on your webhook.
     *
     * @param float|null $timeout How long the waits between asks may add up to, in seconds.
     *     Default 60 (`DEFAULT_WAIT_TIMEOUT`).
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if the id is empty
     */
    public function waitForResult(string $id, ?float $timeout = null): AsyncResult
    {
        $limit = $timeout ?? self::DEFAULT_WAIT_TIMEOUT;
        $waited = 0.0;
        for ($wait = self::FIRST_WAIT_SECONDS; ; $wait = min($wait * 2, self::LONGEST_WAIT_SECONDS)) {
            $result = $this->getResult($id);
            if ($result->status !== AsyncResult::PENDING) {
                return $result;
            }
            if ($waited + $wait > $limit) {
                throw new DetoxifyException(
                    "The result was still pending after {$waited} seconds of waiting.",
                    'wait_timeout',
                    null,
                );
            }
            ($this->sleep)($wait);
            $waited += $wait;
        }
    }

    /**
     * What `submit()` and `submitLarge()` check before sending anything.
     *
     * @return string|null The model in force.
     */
    private function submitting(string $text, string $environment, ?string $model): ?string
    {
        $this->serverOnly('make an asynchronous call');
        if ($environment === '') {
            throw new \InvalidArgumentException(
                "submit() takes the environment whose webhooks get the result, such as 'production'.",
            );
        }
        // Checked for the whole text first: cutting assumes UTF-8, and no segment should be
        // taken, and charged, of a text that is then refused.
        if (preg_match('//u', $text) !== 1) {
            throw new \InvalidArgumentException('submit() takes text encoded as UTF-8.');
        }

        return self::checkedModel($model) ?? $this->model;
    }

    private function submitOne(string $text, string $environment, ?string $model): Submission
    {
        $fields = $model === null
            ? ['text' => $text, 'environment' => $environment]
            : ['text' => $text, 'model' => $model, 'environment' => $environment];
        try {
            $body = json_encode($fields, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new \InvalidArgumentException(
                'submit() takes text, an environment and a model encoded as UTF-8.',
                0,
                $e,
            );
        }

        // Taken, to be answered later (a 202). Scores at once (a 200) are not what was asked for.
        return $this->call('POST', '/v1/analyze', $body, 202, self::readSubmission(...));
    }

    /**
     * Asynchronous calls and their results are a server's: the API refuses a publishable key
     * for them, so a client in client mode says so before sending anything.
     */
    private function serverOnly(string $what): void
    {
        if ($this->mode !== self::MODE_SERVER) {
            throw self::configuration(
                "A client in client mode cannot {$what}: do it on your server, with your API key.",
            );
        }
    }

    /**
     * Scores one piece of text.
     *
     * A text too long for one request is sent in segments (see `$splitLongTexts`), and each
     * score is the highest among them: a text is as toxic as its worst part. Use
     * `analyzeSegments()` for each segment's own scores.
     *
     * @param string|null $model The model to score this text with, in place of the client's.
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if the text is not valid UTF-8
     */
    public function analyze(string $text, ?string $model = null): AnalyzeResult
    {
        $results = $this->analyzeSegments($text, $model);
        $first = $results[0];
        if (count($results) === 1) {
            return $first;
        }

        // Results cannot be changed, so the highest scores go into a new one. Only the scores
        // the model has: one the first segment does not have stays absent.
        $highest = $first->scores->toArray();
        foreach (array_slice($results, 1) as $other) {
            foreach ($other->scores->toArray() as $field => $score) {
                if (isset($highest[$field]) && $score > $highest[$field]) {
                    $highest[$field] = $score;
                }
            }
        }

        return new AnalyzeResult($first->model, self::scoresOf($highest));
    }

    /**
     * Scores a text segment by segment: one result for each segment it was sent in, in order.
     * Always a list, of one result when the text fits in one request (or `$splitLongTexts` is
     * off). Segments are sent one after another; the first error is thrown and nothing more
     * is sent.
     *
     * @param string|null $model The model to score this text with, in place of the client's.
     * @return non-empty-list<AnalyzeResult>
     * @throws DetoxifyException or one of its subclasses
     * @throws \InvalidArgumentException if the text is not valid UTF-8
     */
    public function analyzeSegments(string $text, ?string $model = null): array
    {
        $model = self::checkedModel($model) ?? $this->model;
        // Checked for the whole text first: cutting assumes UTF-8, and no segment should be
        // sent, and charged, for a text that is then refused.
        if (preg_match('//u', $text) !== 1) {
            throw new \InvalidArgumentException('analyze() takes text encoded as UTF-8.');
        }
        $results = [];
        $segments = $this->splitLongTexts ? Segments::of($text, self::maxTextLengthOf($model)) : [$text];
        foreach ($segments as $segment) {
            $results[] = $this->analyzeOne($segment, $model);
        }
        // Segments::of() never returns an empty list; this says so to static analysis.
        assert($results !== []);

        return $results;
    }

    /** One request's worth of text: from the cache, or from the API with retries. */
    private function analyzeOne(string $text, ?string $model): AnalyzeResult
    {
        // No model named is no `model` sent: the request it always was.
        $fields = $model === null ? ['text' => $text] : ['text' => $text, 'model' => $model];
        try {
            $body = json_encode($fields, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new \InvalidArgumentException('analyze() takes text, and a model, encoded as UTF-8.', 0, $e);
        }
        $store = $this->store;
        $key = $store !== null ? self::cacheKey($this->baseUrl, $text, $model) : self::memoryKey($text, $model);
        if ($store !== null) {
            $kept = $this->storeCall('get', static fn (): ?string => $store->get($key));
            // Read with the checks made on a response; anything else in the store is a miss.
            $cached = $kept !== null ? self::readResult(json_decode($kept, true)) : null;
        } else {
            $cached = $this->cache?->get($key);
        }
        if ($cached !== null) {
            return $cached;
        }

        $result = $this->call('POST', '/v1/analyze', $body, 200, self::readResult(...));
        if ($store !== null) {
            $this->storeCall('set', static function () use ($store, $key, $result): null {
                $store->set($key, self::encodeResult($result), self::CACHE_TTL_SECONDS);

                return null;
            });
        } else {
            $this->cache?->set($key, $result);
        }

        return $result;
    }

    /**
     * The key a result is kept under in a store: a hash of the API's address, the model and the
     * text, never the text itself, so a store holds nothing a person wrote. The same in every
     * Detoxify client, so clients in different languages share one store.
     *
     * No model named and `original` named are the same request to the API, and have one key.
     */
    public static function cacheKey(string $baseUrl, string $text, ?string $model = null): string
    {
        $base = rtrim($baseUrl, '/');

        return self::CACHE_KEY_PREFIX
            . hash('sha256', $base . "\n" . ($model ?? self::DEFAULT_MODEL) . "\n" . $text);
    }

    /**
     * The memory cache's key: one model's result for a text is never another's, and no model is
     * the default model named. The model's length comes first so that no text can be mistaken
     * for a model and a text.
     */
    private static function memoryKey(string $text, ?string $model): string
    {
        $model ??= self::DEFAULT_MODEL;

        return strlen($model) . ':' . $model . $text;
    }

    /** Where a text for this model is split: its own limit, or the default's for one unknown here. */
    public static function maxTextLengthOf(?string $model): int
    {
        return $model !== null ? self::MAX_TEXT_LENGTHS[$model] ?? self::MAX_TEXT_LENGTH : self::MAX_TEXT_LENGTH;
    }

    /** A result as a store keeps it: the API's own JSON, with the scores it has, and nothing else. */
    private static function encodeResult(AnalyzeResult $result): string
    {
        return json_encode(
            ['model' => $result->model, 'scores' => $result->scores->toArray()],
            JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR,
        );
    }

    /**
     * One read or write of the store. Whatever it throws must not fail the call it is part of:
     * it is reported and answers nothing. So is a call slower than the limit, though by then it
     * has answered, and what it answered is used.
     *
     * @param \Closure(): ?string $call
     */
    private function storeCall(string $operation, \Closure $call): ?string
    {
        $answer = null;
        $error = null;
        $started = hrtime(true);
        try {
            $answer = $call();
        } catch (\Throwable $thrown) {
            $error = $thrown;
        }
        $took = (hrtime(true) - $started) / 1e9;
        if ($error === null && $took > $this->cacheTimeout) {
            $error = new \RuntimeException(sprintf(
                "The cache store's %s took %.3f s; the limit is %s s.",
                $operation,
                $took,
                $this->cacheTimeout,
            ));
        }
        if ($error !== null && $this->onCacheError !== null) {
            try {
                ($this->onCacheError)($error, $operation);
            } catch (\Throwable) {
                // A hook that throws must not fail the call either.
            }
        }

        return $answer;
    }

    /**
     * One call to the API: its attempts, the waits between them, and one change of key.
     *
     * @template T of object
     * @param 'GET'|'POST' $method
     * @param string|null $body What is sent as JSON; null sends no body, and no content type.
     * @param int $ok The one status that is this call's answer.
     * @param \Closure(mixed): (T|null) $read What the answer's body holds, or null if it is not that.
     * @return T
     */
    private function call(string $method, string $path, ?string $body, int $ok, \Closure $read): object
    {
        $refreshed = false;
        for ($retry = 0; ;) {
            $credential = $this->credential();
            $outcome = $this->attempt($method, $path, $body, $ok, $read, $credential);
            if (!is_array($outcome)) {
                return $outcome;
            }
            [$error, $retried] = $outcome;

            // An expired publishable key is not a failure to wait out: get another and send the
            // request again at once. Once for each call, so a server handing out dead keys ends
            // in its error, not in a loop.
            if (
                $error->errorCode === 'publishable_key_expired'
                && $this->keyFunction !== null
                && $credential !== null
                && !$refreshed
            ) {
                $refreshed = true;
                // Forgotten before the function is asked, so if it fails the dead key is not
                // sent again: the next call asks afresh.
                $this->publishableKey = null;
                continue;
            }

            if (!$retried || $retry >= $this->maxRetries) {
                throw $error;
            }
            ($this->sleep)($this->delay($error, $retry));
            $retry++;
        }
    }

    /** The key to send: the API key, or the publishable key, fetched if there is none yet. */
    private function credential(): ?string
    {
        if ($this->mode === self::MODE_SERVER) {
            return $this->apiKey;
        }
        if ($this->publishableKey !== null || $this->keyFunction === null) {
            return $this->publishableKey;
        }

        // What the function throws is the caller's own error, passed on as it is.
        return $this->publishableKey = self::checkedPublishableKey(($this->keyFunction)());
    }

    /**
     * @template T of object
     * @param 'GET'|'POST' $method
     * @param \Closure(mixed): (T|null) $read
     * @return T|array{DetoxifyException, bool} The result, or the error and whether to retry it.
     */
    private function attempt(
        string $method,
        string $path,
        ?string $body,
        int $ok,
        \Closure $read,
        // Kept out of stack traces: an error made below records this call's arguments.
        #[\SensitiveParameter]
        ?string $credential,
    ): object|array {
        $retryAfterHeader = null;
        $curl = curl_init($this->baseUrl . $path);
        $headers = [
            'Accept: application/json',
            'User-Agent: detoxify-sh-php/' . self::VERSION . ' (php/' . PHP_VERSION . ')',
        ];
        if ($body !== null) {
            $headers[] = 'Content-Type: application/json';
        }
        if ($credential !== null) {
            $headers[] = 'Authorization: Bearer ' . $credential;
        }
        curl_setopt_array($curl, ($method === 'GET' || $body === null
            // Nothing is sent with a GET: no body, and so no content type.
            ? [CURLOPT_HTTPGET => true]
            : [CURLOPT_POST => true, CURLOPT_POSTFIELDS => $body]
        ) + [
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

        return self::interpret($status, $ok, $retryAfterHeader, $content, $read);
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
     * @template T of object
     * @param \Closure(mixed): (T|null) $read
     * @return T|array{DetoxifyException, bool}
     */
    private static function interpret(
        int $status,
        int $ok,
        ?string $retryAfterHeader,
        string $content,
        \Closure $read,
    ): object|array {
        $retryAfter = self::parseRetryAfter($retryAfterHeader);
        $data = json_decode($content, true);

        // The one status that is this call's answer. Any other 2xx is not: scores in answer to
        // submit(), or a 202 in answer to analyze(), falls through to "unexpected" below.
        if ($status === $ok) {
            $result = $read($data);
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

    /**
     * The API's answer to analyze, checked; null when it is not one. It must have `toxicity`,
     * whatever the model, and has whichever of the other scores it sent as numbers.
     *
     * @internal Public only for `Webhooks`, which reads a delivery's result by the same rule.
     */
    public static function readResult(mixed $data): ?AnalyzeResult
    {
        if (!is_array($data) || !is_string($data['model'] ?? null) || !is_array($data['scores'] ?? null)) {
            return null;
        }
        $scores = [];
        foreach (self::SCORE_FIELDS as $field) {
            $value = $data['scores'][$field] ?? null;
            if (is_int($value) || is_float($value)) {
                $scores[$field] = (float) $value;
            } elseif ($field === 'toxicity') {
                return null;
            }
        }

        return new AnalyzeResult($data['model'], self::scoresOf($scores));
    }

    /** @param array<string, float> $scores Under the API's names; `toxicity` is among them. */
    private static function scoresOf(array $scores): Scores
    {
        return new Scores(
            $scores['toxicity'],
            $scores['severe_toxicity'] ?? null,
            $scores['obscene'] ?? null,
            $scores['threat'] ?? null,
            $scores['insult'] ?? null,
            $scores['identity_attack'] ?? null,
            $scores['sexual_explicit'] ?? null,
        );
    }

    private static function readPublishableKey(mixed $data): ?PublishableKey
    {
        if (
            !is_array($data)
            || !is_string($data['id'] ?? null)
            || !is_string($data['publishable_key'] ?? null)
            || !is_string($data['expires_at'] ?? null)
        ) {
            return null;
        }
        $origins = $data['allowed_origins'] ?? null;
        $deviceKey = $data['device_key'] ?? null;
        $maxUnits = $data['max_units'] ?? null;
        $label = $data['label'] ?? null;

        return new PublishableKey(
            $data['id'],
            $data['publishable_key'],
            $data['expires_at'],
            is_array($origins) ? array_values(array_filter($origins, is_string(...))) : null,
            is_string($deviceKey) ? $deviceKey : null,
            is_int($maxUnits) ? $maxUnits : null,
            is_string($label) ? $label : null,
        );
    }

    /**
     * An id as one segment of a path, whatever it holds: every byte but letters, digits and
     * `-._~` percent-encoded, so no id can name another path.
     */
    private static function pathSegment(string $id): string
    {
        return rawurlencode($id);
    }

    private static function readSubmission(mixed $data): ?Submission
    {
        if (
            !is_array($data)
            || !is_string($data['id'] ?? null)
            || !is_string($data['status'] ?? null)
            || !is_string($data['environment'] ?? null)
        ) {
            return null;
        }

        return new Submission($data['id'], $data['status'], $data['environment']);
    }

    private static function readAsyncResult(mixed $data): ?AsyncResult
    {
        if (!is_array($data) || !is_string($data['id'] ?? null)) {
            return null;
        }
        $status = $data['status'] ?? null;
        if ($status === AsyncResult::PENDING) {
            return new AsyncResult($data['id'], $status);
        }
        if ($status === AsyncResult::COMPLETED) {
            $result = self::readResult($data['result'] ?? null);

            return $result !== null ? new AsyncResult($data['id'], $status, $result) : null;
        }
        $error = $status === AsyncResult::FAILED ? self::readResultError($data['error'] ?? null) : null;

        return $error !== null ? new AsyncResult($data['id'], AsyncResult::FAILED, null, $error) : null;
    }

    /**
     * Why a call could not be scored, as a result or a webhook's delivery says it; null when
     * it does not say, with a code and a message.
     *
     * @internal Public only for `Webhooks`.
     */
    public static function readResultError(mixed $data): ?ResultError
    {
        if (!is_array($data) || !is_string($data['code'] ?? null) || !is_string($data['message'] ?? null)) {
            return null;
        }

        return new ResultError($data['code'], $data['message']);
    }

    /** A model's name as given, or null for none; an empty one is a mistake in the setup. */
    private static function checkedModel(?string $model): ?string
    {
        if ($model === '') {
            throw self::configuration("model must be the name of a model, such as 'textdetox'.");
        }

        return $model;
    }

    /**
     * A publishable key as given or fetched, or the reason it cannot be one. The key is never
     * put in the error, nor left in its stack trace.
     */
    private static function checkedPublishableKey(#[\SensitiveParameter] mixed $key): string
    {
        if (!is_string($key) || $key === '') {
            throw self::configuration('The publishable key must be a string (dtxp_…).');
        }
        if (str_starts_with($key, self::API_KEY_PREFIX)) {
            throw self::configuration(
                'That is an API key, not a publishable key. An API key must never reach a browser or device: '
                . 'have your server mint a publishable key (createPublishableKey) and send that.',
            );
        }

        return $key;
    }

    /** A mistake in how the client was set up, found before anything is sent. */
    private static function configuration(string $message): DetoxifyException
    {
        return new DetoxifyException($message, 'invalid_configuration', null);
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
