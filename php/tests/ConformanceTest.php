<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\AnalyzeResult;
use DetoxifySh\AsyncResult;
use DetoxifySh\Client;
use DetoxifySh\Exception\DetoxifyException;
use DetoxifySh\Submission;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * Plays every case in conformance/cases.json against this client. The rules for a
 * runner are at the top of that file.
 */
final class ConformanceTest extends TestCase
{
    /** @return array<string, mixed> */
    private static function cases(): array
    {
        return json_decode((string) file_get_contents(\CONFORMANCE . '/cases.json'), true, 512, JSON_THROW_ON_ERROR);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function provide(): iterable
    {
        foreach (self::cases()['cases'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /**
     * A case's text: its `text`, then each of its `repeat` runs.
     *
     * @param array<string, mixed> $case
     */
    private static function textOf(array $case): string
    {
        $text = $case['text'] ?? '';
        foreach ($case['repeat'] ?? [] as $run) {
            $text .= str_repeat($run['unit'], $run['times']);
        }

        return $text;
    }

    /** UTF-16 code units, counted another way than the client does: characters, plus one for each beyond U+FFFF. */
    private static function utf16Length(string $text): int
    {
        return (int) preg_match_all('/./su', $text) + (int) preg_match_all('/[\x{10000}-\x{10FFFF}]/u', $text);
    }

    /**
     * Every string passed to a call in the error's stack trace, when PHP records arguments.
     *
     * @return list<string>
     */
    public static function stringArguments(\Throwable $error): array
    {
        $strings = [];
        foreach ($error->getTrace() as $frame) {
            foreach ($frame['args'] ?? [] as $argument) {
                if (is_string($argument)) {
                    $strings[] = $argument;
                }
            }
        }

        return $strings;
    }

    /** @return array{model: string, scores: array<string, float>} */
    private static function resultOf(AnalyzeResult $result): array
    {
        return ['model' => $result->model, 'scores' => $result->scores->toArray()];
    }

    /** @return array{id: string, status: string, environment: string} */
    private static function submissionOf(Submission $submission): array
    {
        return ['id' => $submission->id, 'status' => $submission->status, 'environment' => $submission->environment];
    }

    /**
     * A result as the cases list one: its result only when completed, its error only when failed.
     *
     * @return array<string, mixed>
     */
    private static function asyncResultOf(AsyncResult $found): array
    {
        $listed = ['id' => $found->id, 'status' => $found->status];
        if ($found->result !== null) {
            $listed['result'] = self::resultOf($found->result);
        }
        if ($found->error !== null) {
            $listed['error'] = ['code' => $found->error->code, 'message' => $found->error->message];
        }

        return $listed;
    }

    public function testCarriesTheApisLongestText(): void
    {
        self::assertSame(self::cases()['maxTextLength'], Client::MAX_TEXT_LENGTH);
        self::assertEquals(self::cases()['maxTextLengths'], Client::MAX_TEXT_LENGTHS);
    }

    private static function control(string $method, string $path): string
    {
        $curl = curl_init(\conformanceServerUrl() . $path);
        curl_setopt_array($curl, [CURLOPT_CUSTOMREQUEST => $method, CURLOPT_RETURNTRANSFER => true]);

        return (string) curl_exec($curl);
    }

    private static function closedPort(): int
    {
        $socket = stream_socket_server('tcp://127.0.0.1:0');
        $name = stream_socket_get_name($socket, false);
        fclose($socket);

        return (int) substr((string) $name, strrpos((string) $name, ':') + 1);
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('provide')]
    public function testCase(array $case): void
    {
        // This client signs no device proofs: PHP runs on servers, which mint keys and do not
        // hold a device's.
        if (($case['requires'] ?? []) !== []) {
            self::markTestSkipped('needs ' . implode(', ', $case['requires']));
        }
        $all = self::cases();
        $name = $case['name'];
        $options = $case['client'];
        $expect = $case['expect'];
        self::control('DELETE', "/_requests/{$name}");

        $saved = getenv('DETOXIFY_API_KEY');
        putenv('DETOXIFY_API_KEY');
        foreach ($case['env'] ?? [] as $variable => $value) {
            putenv("{$variable}={$value}");
        }

        $delays = [];
        $arguments = [
            'baseUrl' => ($case['connect'] ?? null) === 'refused'
                ? 'http://127.0.0.1:' . self::closedPort()
                : \conformanceServerUrl() . "/case/{$name}",
            'sleep' => static function (float $seconds) use (&$delays): void {
                $delays[] = $seconds;
            },
        ];
        if (array_key_exists('apiKey', $options)) {
            $arguments['apiKey'] = $options['apiKey'];
        }
        if (array_key_exists('maxRetries', $options)) {
            $arguments['maxRetries'] = $options['maxRetries'];
        }
        if (array_key_exists('timeoutMs', $options)) {
            $arguments['timeout'] = $options['timeoutMs'] / 1000;
        }
        if (array_key_exists('splitLongTexts', $options)) {
            $arguments['splitLongTexts'] = $options['splitLongTexts'];
        }
        if (array_key_exists('mode', $options)) {
            $arguments['mode'] = $options['mode'];
        }
        if (array_key_exists('model', $options)) {
            $arguments['model'] = $options['model'];
        }
        // What one call is given: its model, when the case names one.
        $call = array_key_exists('model', $case['call'] ?? []) ? ['model' => $case['call']['model']] : [];
        $keys = $options['publishableKeys'] ?? null;
        $keyFetches = 0;
        if ($keys !== null) {
            $arguments['publishableKey'] = static function () use ($keys, &$keyFetches): string {
                return $keys[min($keyFetches++, count($keys) - 1)];
            };
        } elseif (array_key_exists('publishableKey', $options)) {
            $arguments['publishableKey'] = $options['publishableKey'];
        }
        $text = self::textOf($case);
        $method = $case['method'] ?? 'analyze';
        $minting = $method === 'createPublishableKey';
        $segmented = $method === 'analyzeSegments';
        $submitting = $method === 'submit' || $method === 'submitLarge';
        $fetching = $method === 'getResult' || $method === 'waitForResult';

        $result = null;
        $error = null;
        $minted = null;
        // What submit, submitLarge, getResult or waitForResult answered, as the cases list it.
        $answered = null;
        try {
            // Making the client is part of the case: a setup the client refuses is its outcome.
            $client = new Client(...$arguments);
            if ($minting) {
                $minted = $client->createPublishableKey(...$case['params']);
            } elseif ($method === 'submit') {
                $answered = self::submissionOf($client->submit($text, $case['environment'], ...$call));
            } elseif ($method === 'submitLarge') {
                $answered = array_map(
                    self::submissionOf(...),
                    $client->submitLarge($text, $case['environment'], ...$call),
                );
            } elseif ($method === 'getResult') {
                $answered = self::asyncResultOf($client->getResult($case['id']));
            } elseif ($method === 'waitForResult') {
                $answered = self::asyncResultOf($client->waitForResult(
                    $case['id'],
                    array_key_exists('waitTimeoutMs', $case) ? $case['waitTimeoutMs'] / 1000 : null,
                ));
            } else {
                $result = $segmented
                    ? $client->analyzeSegments($text, ...$call)
                    : [$client->analyze($text, ...$call)];
            }
        } catch (DetoxifyException $caught) {
            $error = $caught;
        } finally {
            $saved === false ? putenv('DETOXIFY_API_KEY') : putenv("DETOXIFY_API_KEY={$saved}");
        }

        if (!array_key_exists('error', $expect)) {
            self::assertNull($error, (string) $error?->getMessage());
        }
        if (array_key_exists('publishableKey', $expect)) {
            self::assertSame($expect['publishableKey'], $minted === null ? null : [
                'id' => $minted->id,
                'key' => $minted->key,
                'expiresAt' => $minted->expiresAt,
                'allowedOrigins' => $minted->allowedOrigins,
                'deviceKey' => $minted->deviceKey,
                'maxUnits' => $minted->maxUnits,
                'label' => $minted->label,
            ]);
        } elseif (array_key_exists('error', $expect)) {
            // Checked below.
        } elseif ($submitting || $fetching) {
            self::assertEquals(
                $expect['submission'] ?? $expect['submissions'] ?? $expect['asyncResult'],
                $answered,
            );
        } else {
            self::assertEquals(
                $segmented ? $expect['results'] : [$expect['result']],
                array_map(self::resultOf(...), $result ?? []),
            );
        }
        if (array_key_exists('error', $expect)) {
            $want = $expect['error'];
            self::assertNotNull($error);
            $class = preg_replace('/Error$/', 'Exception', $want['class']);
            self::assertSame("DetoxifySh\\Exception\\{$class}", $error::class);
            self::assertSame(
                [
                    'code' => $want['code'],
                    'status' => $want['status'],
                    'helpUrl' => $want['helpUrl'],
                    'details' => $want['details'],
                    'retryAfter' => $want['retryAfter'],
                ],
                [
                    'code' => $error->errorCode,
                    'status' => $error->status,
                    'helpUrl' => $error->helpUrl,
                    'details' => $error->details === null
                        ? null
                        : array_map(static fn ($detail) => ['path' => $detail->path, 'message' => $detail->message], $error->details),
                    'retryAfter' => $error->retryAfter,
                ],
            );
            if (array_key_exists('message', $want)) {
                self::assertSame($want['message'], $error->getMessage());
            }
            $secrets = [$all['apiKey'], ...($keys ?? [])];
            if (array_key_exists('publishableKey', $options)) {
                $secrets[] = $options['publishableKey'];
            }
            foreach ($secrets as $secret) {
                self::assertStringNotContainsString($secret, (string) $error);
                // What a logger would write of the calls that led here.
                self::assertNotContains($secret, self::stringArguments($error));
            }
        }

        $planned = $expect['delays'] ?? [];
        self::assertCount(count($planned), $delays);
        foreach ($planned as $retry => $want) {
            if ($want === 'backoff') {
                self::assertGreaterThanOrEqual(0.25 * 2 ** $retry, $delays[$retry]);
                self::assertLessThanOrEqual(0.75 * 2 ** $retry, $delays[$retry]);
            } else {
                self::assertEquals($want, $delays[$retry]);
            }
        }

        $requests = json_decode(self::control('GET', "/_requests/{$name}"), true);
        if ($expect['attempts'] !== null) {
            self::assertCount($expect['attempts'], $requests);
        }
        $sent = [];
        $models = [];
        // The model in force: the call's, else the client's, else none, and then none is sent.
        $model = $call['model'] ?? $options['model'] ?? null;
        foreach ($requests as $request) {
            self::assertMatchesRegularExpression('/' . str_replace('/', '\/', $all['userAgent']) . '/', $request['headers']['user-agent']);
            // No device key is ever given to this client, so nothing may be signed.
            self::assertArrayNotHasKey('dpop', $request['headers']);
            if ($fetching) {
                // A GET for the id as one segment of the path, with the key, and nothing in a body.
                self::assertSame('GET', $request['method']);
                self::assertSame($expect['request']['path'] ?? "/v1/results/{$case['id']}", $request['path']);
                self::assertSame('', $request['body']);
                self::assertArrayNotHasKey('content-type', $request['headers']);
                continue;
            }
            self::assertSame('POST', $request['method']);
            self::assertSame($minting ? '/v1/publishable-keys' : '/v1/analyze', $request['path']);
            self::assertStringStartsWith('application/json', $request['headers']['content-type']);
            $body = json_decode($request['body'], true);
            if ($minting) {
                // An object even when empty: {} and not [].
                self::assertInstanceOf(\stdClass::class, json_decode($request['body']));
                self::assertSame($expect['request']['body'] ?? [], $body);
                continue;
            }
            $wanted = $model === null ? ['text'] : ['model', 'text'];
            // An environment is sent by submit, the one the call named, and by nothing else.
            if ($submitting) {
                array_unshift($wanted, 'environment');
                self::assertSame($case['environment'], $body['environment']);
            }
            $found = array_keys($body);
            sort($found);
            self::assertSame($wanted, $found);
            $sent[] = $body['text'];
            $models[] = $body['model'] ?? null;
        }
        if (array_key_exists('keyFetches', $expect)) {
            self::assertSame($expect['keyFetches'], $keyFetches);
        }
        if (array_key_exists('authorizations', $expect)) {
            self::assertSame(
                $expect['authorizations'],
                array_map(static fn (array $request) => $request['headers']['authorization'] ?? null, $requests),
            );
        }
        if (array_key_exists('authorization', $expect['request'] ?? [])) {
            self::assertSame($expect['request']['authorization'], $requests[0]['headers']['authorization'] ?? null);
        }
        if (array_key_exists('method', $expect['request'] ?? [])) {
            self::assertSame($expect['request']['method'], $requests[0]['method']);
        }
        if (array_key_exists('path', $expect['request'] ?? [])) {
            self::assertSame($expect['request']['path'], $requests[0]['path']);
        }
        if ($minting || $fetching) {
            return;
        }
        if (array_key_exists('body', $expect['request'] ?? [])) {
            self::assertEquals($expect['request']['body'], json_decode($requests[0]['body'], true));
        }
        self::assertSame($expect['models'] ?? array_fill(0, count($requests), $model), $models);
        if (array_key_exists('segments', $expect)) {
            self::assertSame($expect['segments'], array_map(self::utf16Length(...), $sent));
            self::assertStringStartsWith(implode('', $sent), $text);
        } else {
            foreach ($sent as $one) {
                self::assertSame($text, $one);
            }
        }
    }
}
