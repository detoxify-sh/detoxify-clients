<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\CacheOptions;
use DetoxifySh\Client;
use DetoxifySh\Exception\InvalidRequestException;
use PHPUnit\Framework\TestCase;

final class ClientTest extends TestCase
{
    public function testDefaultsToProductionAndTrimsATrailingSlash(): void
    {
        self::assertSame('https://api.detoxify.sh', (new Client(null))->baseUrl);
        self::assertSame('https://api.example.test', (new Client(null, 'https://api.example.test/'))->baseUrl);
    }

    public function testNeverShowsItsKey(): void
    {
        $client = new Client('dtx_secret');
        self::assertStringNotContainsString('dtx_secret', print_r($client, true));
        self::assertStringNotContainsString('dtx_secret', var_export((array) [$client->baseUrl], true));
    }

    public function testRefusesTextThatIsNotUtf8BeforeCalling(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        (new Client(null, 'http://127.0.0.1:1'))->analyze("\xff\xfe");
    }

    public function testReadsRetryAfterAsAnHttpDateToo(): void
    {
        $seconds = Client::parseRetryAfter(gmdate('D, d M Y H:i:s \G\M\T', time() + 5));
        self::assertGreaterThanOrEqual(4, $seconds);
        self::assertLessThanOrEqual(6, $seconds);
        self::assertSame(7, Client::parseRetryAfter(' 7 '));
        self::assertNull(Client::parseRetryAfter('soon'));
    }

    public function testTheVersionIsTheOneEverythingElseSays(): void
    {
        $version = trim((string) file_get_contents(__DIR__ . '/../../VERSION'));
        self::assertSame($version, Client::VERSION);
    }

    /** The conformance server's requests for one case, cleared before the test plays it. */
    private static function control(string $method, string $case): string
    {
        $curl = curl_init(\conformanceServerUrl() . "/_requests/{$case}");
        curl_setopt_array($curl, [CURLOPT_CUSTOMREQUEST => $method, CURLOPT_RETURNTRANSFER => true]);

        return (string) curl_exec($curl);
    }

    /** @return list<string> The texts the server was sent for the case. */
    private static function textsSent(string $case): array
    {
        $requests = json_decode(self::control('GET', $case), true);

        return array_map(
            static fn (array $request): string => json_decode($request['body'], true)['text'],
            is_array($requests) ? $requests : [],
        );
    }

    private static function clientFor(string $case, CacheOptions|false|null $cache = new CacheOptions()): Client
    {
        self::control('DELETE', $case);

        return new Client(null, \conformanceServerUrl() . "/case/{$case}", cache: $cache);
    }

    public function testAnswersTheSameTextAgainFromMemoryByDefault(): void
    {
        self::control('DELETE', 'success');
        $client = new Client(null, \conformanceServerUrl() . '/case/success');
        $first = $client->analyze('hi');
        self::assertSame($first, $client->analyze('hi'));
        self::assertSame(['hi'], self::textsSent('success'));
    }

    public function testCallsTheApiForADifferentText(): void
    {
        $client = self::clientFor('success');
        foreach (['hi', 'hi ', 'Hi', '1', '01'] as $text) {
            $client->analyze($text);
        }
        self::assertSame(['hi', 'hi ', 'Hi', '1', '01'], self::textsSent('success'));
    }

    public function testDoesNotKeepAnError(): void
    {
        $client = self::clientFor('error_invalid_request');
        foreach ([1, 2] as $_) {
            try {
                $client->analyze('hi');
                self::fail('expected an error');
            } catch (InvalidRequestException) {
            }
        }
        self::assertSame(['hi', 'hi'], self::textsSent('error_invalid_request'));
    }

    /** @return array<string, array{CacheOptions|false|null}> */
    public static function off(): array
    {
        return ['false' => [false], 'null' => [null], 'maxSize 0' => [new CacheOptions(maxSize: 0)]];
    }

    #[\PHPUnit\Framework\Attributes\DataProvider('off')]
    public function testTheCacheIsOffWithFalseNullOrMaxSize0(CacheOptions|false|null $cache): void
    {
        $client = self::clientFor('success', $cache);
        $client->analyze('hi');
        $client->analyze('hi');
        self::assertSame(['hi', 'hi'], self::textsSent('success'));
    }

    public function testTheCacheFollowsTheSizeAndAgeItIsGiven(): void
    {
        $now = 0.0;
        $client = self::clientFor('success', new CacheOptions(1, 1.0, static function () use (&$now): float {
            return $now;
        }));
        $client->analyze('a');
        $client->analyze('b');
        $client->analyze('a');
        $now = 0.999;
        $client->analyze('a');
        $now = 1.0;
        $client->analyze('a');
        self::assertSame(['a', 'b', 'a', 'a'], self::textsSent('success'));
    }

    /** Two segments: more than one request's worth, with sentences to cut at. */
    private static function longText(): string
    {
        return str_repeat('First part. ', 1_500) . str_repeat('Second part. ', 1_000);
    }

    /**
     * The scores the conformance server answers a case's requests with, in order.
     *
     * @return list<array<string, float>>
     */
    private static function answersOf(string $case): array
    {
        $all = json_decode((string) file_get_contents(\CONFORMANCE . '/cases.json'), true, 512, JSON_THROW_ON_ERROR);
        foreach ($all['cases'] as $entry) {
            if ($entry['name'] === $case) {
                return array_map(static fn (array $response): array => $response['body']['scores'], $entry['responses']);
            }
        }
        self::fail("no case {$case}");
    }

    public function testALongTextIsSentInSegmentsAndAnalyzeReturnsEachScoresHighest(): void
    {
        [$first, $second] = self::answersOf('split_at_sentence');
        $result = self::clientFor('split_at_sentence')->analyze(self::longText());

        $sent = self::textsSent('split_at_sentence');
        self::assertCount(2, $sent);
        self::assertSame(self::longText(), implode('', $sent));
        self::assertSame('original', $result->model);
        $highest = [];
        foreach ($first as $field => $score) {
            $highest[$field] = max($score, $second[$field]);
        }
        self::assertNotEquals($first, $highest);
        self::assertNotEquals($second, $highest);
        self::assertEquals($highest, $result->scores->toArray());
    }

    public function testAnalyzeSegmentsGivesOneResultPerSegmentAndAListOfOneForAShortText(): void
    {
        $client = self::clientFor('split_at_sentence');
        $results = $client->analyzeSegments(self::longText());

        self::assertEquals(
            self::answersOf('split_at_sentence'),
            array_map(static fn ($result) => $result->scores->toArray(), $results),
        );
        self::assertCount(1, $client->analyzeSegments('short'));
    }

    public function testCachesEachSegmentSoARepeatSendsNothing(): void
    {
        $client = self::clientFor('split_at_sentence');
        $whole = $client->analyze(self::longText());
        $segments = $client->analyzeSegments(self::longText());

        self::assertEquals($whole, $client->analyze(self::longText()));
        // What the cache holds is each segment's own result, not the highest of them.
        self::assertEquals(self::answersOf('split_at_sentence')[0], $segments[0]->scores->toArray());
        self::assertNotEquals($whole->scores, $segments[0]->scores);
        // A segment on its own is the same request, so it is answered from memory too.
        $client->analyze(self::textsSent('split_at_sentence')[1]);
        self::assertCount(2, self::textsSent('split_at_sentence'));
    }

    public function testALongTextIsSentWholeWithSplitLongTextsOff(): void
    {
        self::control('DELETE', 'success');
        $client = new Client(null, \conformanceServerUrl() . '/case/success', splitLongTexts: false);

        self::assertCount(1, $client->analyzeSegments(self::longText()));
        self::assertSame([self::longText()], self::textsSent('success'));
    }

    public function testSendsNothingOfALongTextThatIsNotUtf8(): void
    {
        $client = self::clientFor('success');
        try {
            $client->analyze(self::longText() . "\xff");
            self::fail('expected an error');
        } catch (\InvalidArgumentException) {
        }
        self::assertSame([], self::textsSent('success'));
    }
}
