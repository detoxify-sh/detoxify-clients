<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\Client;
use DetoxifySh\Exception\DetoxifyException;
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
        $text = $case['text'];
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

    public function testCarriesTheApisLongestText(): void
    {
        self::assertSame(self::cases()['maxTextLength'], Client::MAX_TEXT_LENGTH);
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
        $text = self::textOf($case);
        $segmented = ($case['method'] ?? 'analyze') === 'analyzeSegments';

        $result = null;
        $error = null;
        try {
            $client = new Client(...$arguments);
            $result = $segmented ? $client->analyzeSegments($text) : [$client->analyze($text)];
        } catch (DetoxifyException $caught) {
            $error = $caught;
        } finally {
            $saved === false ? putenv('DETOXIFY_API_KEY') : putenv("DETOXIFY_API_KEY={$saved}");
        }

        if (!array_key_exists('error', $expect)) {
            self::assertNull($error, (string) $error?->getMessage());
            self::assertEquals(
                $segmented ? $expect['results'] : [$expect['result']],
                array_map(
                    static fn ($one) => ['model' => $one->model, 'scores' => $one->scores->toArray()],
                    $result ?? [],
                ),
            );
        } else {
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
            self::assertStringNotContainsString($all['apiKey'], (string) $error);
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
        foreach ($requests as $request) {
            self::assertSame('POST', $request['method']);
            self::assertSame('/v1/analyze', $request['path']);
            self::assertStringStartsWith('application/json', $request['headers']['content-type']);
            self::assertMatchesRegularExpression('/' . str_replace('/', '\/', $all['userAgent']) . '/', $request['headers']['user-agent']);
            $body = json_decode($request['body'], true);
            self::assertSame(['text'], array_keys($body));
            $sent[] = $body['text'];
        }
        if (array_key_exists('segments', $expect)) {
            self::assertSame($expect['segments'], array_map(self::utf16Length(...), $sent));
            self::assertStringStartsWith(implode('', $sent), $text);
        } else {
            foreach ($sent as $one) {
                self::assertSame($text, $one);
            }
        }
        if (array_key_exists('authorization', $expect['request'] ?? [])) {
            self::assertSame($expect['request']['authorization'], $requests[0]['headers']['authorization'] ?? null);
        }
    }
}
