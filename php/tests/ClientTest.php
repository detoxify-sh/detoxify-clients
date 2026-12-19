<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\CacheOptions;
use DetoxifySh\Client;
use DetoxifySh\Exception\AuthenticationException;
use DetoxifySh\Exception\DetoxifyException;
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

    /** @return list<array<string, mixed>> The bodies the server was sent for the case. */
    private static function bodiesSent(string $case): array
    {
        $requests = json_decode(self::control('GET', $case), true);

        return array_map(
            static fn (array $request): array => json_decode($request['body'], true),
            is_array($requests) ? $requests : [],
        );
    }

    public function testKeepsEachModelsAnswerForATextApartAndNoModelsWithTheDefaults(): void
    {
        $client = self::clientFor('success');
        foreach ([1, 2] as $_) {
            $client->analyze('hi');
            $client->analyze('hi', model: 'textdetox');
            // The default model named is no model named: answered from memory both times.
            $client->analyze('hi', model: 'detoxify');
        }
        // A text that looks like a model and a text is still only a text.
        $client->analyze('9:textdetoxhi');
        $client->analyze('8:detoxifyhi');

        self::assertEquals(
            [
                ['text' => 'hi'],
                ['text' => 'hi', 'model' => 'textdetox'],
                ['text' => '9:textdetoxhi'],
                ['text' => '8:detoxifyhi'],
            ],
            self::bodiesSent('success'),
        );
    }

    public function testTheDefaultModelsAnswerWithOnlyToxicityIsAResult(): void
    {
        $result = self::clientFor('detoxify_with_one_score', false)->analyze('hello');

        self::assertSame('detoxify', $result->model);
        self::assertSame(['toxicity' => 0.4], $result->scores->toArray());
        self::assertNull($result->scores->identityAttack);
    }

    public function testTakesAModelForEveryCallWhichACallMayReplaceAndRefusesAnEmptyName(): void
    {
        self::control('DELETE', 'model_of_client');
        $client = new Client(null, \conformanceServerUrl() . '/case/model_of_client', cache: false, model: 'textdetox');

        self::assertSame('textdetox', $client->model);
        self::assertNull((new Client(null))->model);
        $client->analyze('hi');
        $client->analyze('hi', model: 'another');
        $client->analyzeSegments('hi', 'a-third');
        self::assertSame(['textdetox', 'another', 'a-third'], array_column(self::bodiesSent('model_of_client'), 'model'));

        self::assertSame('invalid_configuration', self::refusal(static fn () => new Client(null, model: ''))->errorCode);
        self::assertSame('invalid_configuration', self::refusal(static fn () => $client->analyze('hi', model: ''))->errorCode);
        self::assertCount(3, self::bodiesSent('model_of_client'));
    }

    public function testAScoreAModelDoesNotGiveIsNullAndHasNoKey(): void
    {
        $result = self::clientFor('model_of_client')->analyze('hi', 'textdetox');

        self::assertSame(0.0012, $result->scores->toxicity);
        self::assertNull($result->scores->severeToxicity);
        self::assertNull($result->scores->identityAttack);
        self::assertSame(['toxicity' => 0.0012], $result->scores->toArray());
    }

    public function testReturnsASeventhScoreFromAModelThatHasOneOverSegmentsToo(): void
    {
        [$answer] = self::answersOf('model_with_seven_scores');
        // Longer than the model takes at once, so it is sent as two segments.
        $text = str_repeat('a', 1_500) . ' ' . str_repeat('b', 1_500);
        $result = self::clientFor('model_with_seven_scores', false)->analyze($text, 'unbiased');

        self::assertCount(2, self::textsSent('model_with_seven_scores'));
        self::assertSame('unbiased', $result->model);
        self::assertSame($answer['sexual_explicit'], $result->scores->sexualExplicit);
        // All seven, the seventh last: the API's order, which a store's value keeps.
        self::assertSame($answer, $result->scores->toArray());
        self::assertSame('sexual_explicit', array_key_last($result->scores->toArray()));
    }

    public function testSplitsAtTheModelsOwnLimitAndAtTheDefaultsForOneItDoesNotKnow(): void
    {
        self::assertSame(1_500, Client::maxTextLengthOf('textdetox'));
        self::assertSame(2_000, Client::maxTextLengthOf('unbiased'));
        self::assertSame(Client::MAX_TEXT_LENGTH, Client::maxTextLengthOf('detoxify'));
        self::assertSame(Client::MAX_TEXT_LENGTH, Client::maxTextLengthOf('a-later-model'));
        self::assertSame(Client::MAX_TEXT_LENGTH, Client::maxTextLengthOf(null));

        $text = str_repeat('Aaaa bbbb cccc. ', 200);
        $client = self::clientFor('success', false);
        self::assertCount(1, $client->analyzeSegments($text));
        self::assertCount(1, $client->analyzeSegments($text, 'a-later-model'));
        self::assertCount(3, $client->analyzeSegments($text, 'textdetox'));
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
        return str_repeat('First part. ', 900) . str_repeat('Second part. ', 600);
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
        self::assertSame('detoxify', $result->model);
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

    /** @return list<string|null> The Authorization header of each request the server was sent for the case. */
    private static function authorizationsSent(string $case): array
    {
        $requests = json_decode(self::control('GET', $case), true);

        return array_map(
            static fn (array $request): ?string => $request['headers']['authorization'] ?? null,
            is_array($requests) ? $requests : [],
        );
    }

    /** The error making a client, or calling it, ends in. */
    private static function refusal(\Closure $make): DetoxifyException
    {
        try {
            $make();
        } catch (DetoxifyException $error) {
            return $error;
        }
        self::fail('expected an error');
    }

    public function testIsInServerModeUnlessAskedAndRefusesAModeItDoesNotKnow(): void
    {
        self::assertSame('server', (new Client(null))->mode);
        self::assertSame(Client::MODE_CLIENT, (new Client(mode: 'client'))->mode);
        self::assertSame('invalid_configuration', self::refusal(static fn () => new Client(null, mode: 'browser'))->errorCode);
    }

    public function testClientModeNeverReadsTheEnvironmentAndRefusesAnApiKey(): void
    {
        $saved = getenv('DETOXIFY_API_KEY');
        putenv('DETOXIFY_API_KEY=dtx_from_env');
        try {
            self::control('DELETE', 'success');
            $base = \conformanceServerUrl() . '/case/success';
            (new Client(baseUrl: $base, mode: 'client', publishableKey: 'dtxp_device'))->analyze('hi');
            (new Client(baseUrl: $base, mode: 'client'))->analyze('hello');
            self::assertSame(['Bearer dtxp_device', null], self::authorizationsSent('success'));

            $error = self::refusal(static fn () => new Client('dtx_secret', mode: 'client'));
            self::assertSame('invalid_configuration', $error->errorCode);
            self::assertNull($error->status);
        } finally {
            $saved === false ? putenv('DETOXIFY_API_KEY') : putenv("DETOXIFY_API_KEY={$saved}");
        }
    }

    public function testRefusesAnApiKeyFromTheEnvironmentThatIsAPublishableKey(): void
    {
        $saved = getenv('DETOXIFY_API_KEY');
        putenv('DETOXIFY_API_KEY=dtxp_misplaced');
        try {
            self::assertSame('invalid_configuration', self::refusal(static fn () => new Client())->errorCode);
        } finally {
            $saved === false ? putenv('DETOXIFY_API_KEY') : putenv("DETOXIFY_API_KEY={$saved}");
        }
    }

    public function testServerModeRefusesAPublishableKeyOrAWayToFetchOne(): void
    {
        foreach (['dtxp_k', static fn (): string => 'dtxp_k'] as $given) {
            $error = self::refusal(static fn () => new Client('dtx_k', mode: 'server', publishableKey: $given));
            self::assertSame('invalid_configuration', $error->errorCode);
            $error = self::refusal(static fn () => new Client(mode: 'server', publishableKey: $given));
            self::assertSame('invalid_configuration', $error->errorCode);
        }
    }

    public function testAPublishableKeyOrAWayToFetchOneMeansClientMode(): void
    {
        $saved = getenv('DETOXIFY_API_KEY');
        putenv('DETOXIFY_API_KEY=dtx_from_env');
        try {
            self::control('DELETE', 'success');
            $base = \conformanceServerUrl() . '/case/success';
            foreach (['dtxp_k', static fn (): string => 'dtxp_k'] as $given) {
                $client = new Client(baseUrl: $base, cache: false, publishableKey: $given);
                self::assertSame(Client::MODE_CLIENT, $client->mode);
                $client->analyze('hi');
                // Client mode, so an API key given beside it is refused.
                $error = self::refusal(static fn () => new Client('dtx_k', publishableKey: $given));
                self::assertSame('invalid_configuration', $error->errorCode);
            }
            self::assertSame(['Bearer dtxp_k', 'Bearer dtxp_k'], self::authorizationsSent('success'));
            self::assertSame(Client::MODE_SERVER, (new Client())->mode);
        } finally {
            $saved === false ? putenv('DETOXIFY_API_KEY') : putenv("DETOXIFY_API_KEY={$saved}");
        }
    }

    public function testNeverPutsARefusedKeyInTheErrorOrItsStackTrace(): void
    {
        $makes = [
            static fn () => new Client('dtx_secret_value', mode: 'client'),
            static fn () => new Client(mode: 'client', publishableKey: 'dtx_secret_value'),
            static fn () => new Client('dtxp_secret_value'),
            static fn () => (new Client(mode: 'client', publishableKey: static fn (): string => 'dtx_secret_value'))
                ->analyze('hi'),
        ];
        foreach ($makes as $make) {
            $error = self::refusal($make);
            self::assertStringNotContainsString('secret_value', (string) $error);
            foreach (ConformanceTest::stringArguments($error) as $argument) {
                self::assertStringNotContainsString('secret_value', $argument);
            }
        }
    }

    public function testAnApiErrorsStackTraceDoesNotHoldTheKeyThatWasSent(): void
    {
        self::control('DELETE', 'error_invalid_request');
        $client = new Client('dtx_secret_value', \conformanceServerUrl() . '/case/error_invalid_request');
        $error = self::refusal(static fn () => $client->analyze('hi'));

        self::assertInstanceOf(InvalidRequestException::class, $error);
        self::assertSame(['Bearer dtx_secret_value'], self::authorizationsSent('error_invalid_request'));
        foreach (ConformanceTest::stringArguments($error) as $argument) {
            self::assertStringNotContainsString('secret_value', $argument);
        }
    }

    public function testFetchesAKeyOnceAndKeepsItForLaterCalls(): void
    {
        self::control('DELETE', 'success');
        $fetches = 0;
        $client = new Client(
            baseUrl: \conformanceServerUrl() . '/case/success',
            cache: false,
            mode: 'client',
            publishableKey: static function () use (&$fetches): string {
                $fetches++;

                return "dtxp_{$fetches}";
            },
        );
        self::assertSame(0, $fetches);
        foreach (['a', 'b', 'c'] as $text) {
            $client->analyze($text);
        }

        self::assertSame(1, $fetches);
        self::assertSame(array_fill(0, 3, 'Bearer dtxp_1'), self::authorizationsSent('success'));
    }

    public function testRefusesAnApiKeyItsKeyFunctionReturnsWithoutSendingIt(): void
    {
        self::control('DELETE', 'success');
        $client = new Client(
            baseUrl: \conformanceServerUrl() . '/case/success',
            mode: 'client',
            publishableKey: static fn (): string => 'dtx_leaked_from_the_server',
        );
        $error = self::refusal(static fn () => $client->analyze('hi'));

        self::assertSame('invalid_configuration', $error->errorCode);
        self::assertStringNotContainsString('leaked', (string) $error);
        self::assertSame([], self::authorizationsSent('success'));
    }

    public function testPassesOnWhatItsKeyFunctionThrowsAndAsksAgainNextTime(): void
    {
        $fail = true;
        $client = new Client(
            baseUrl: \conformanceServerUrl() . '/case/success',
            mode: 'client',
            publishableKey: static function () use (&$fail): string {
                if ($fail) {
                    throw new \RuntimeException('your server said no');
                }

                return 'dtxp_ok';
            },
        );
        try {
            $client->analyze('hi');
            self::fail('expected an error');
        } catch (\RuntimeException $error) {
            self::assertSame('your server said no', $error->getMessage());
            self::assertNotInstanceOf(DetoxifyException::class, $error);
        }
        $fail = false;
        self::assertSame('detoxify', $client->analyze('hi')->model);
    }

    public function testAFailedRefreshDoesNotLeaveTheExpiredKeyInUse(): void
    {
        self::control('DELETE', 'client_mode_fixed_key_expired');
        $fetches = 0;
        $client = new Client(
            baseUrl: \conformanceServerUrl() . '/case/client_mode_fixed_key_expired',
            mode: 'client',
            publishableKey: static function () use (&$fetches): string {
                if (++$fetches === 2) {
                    throw new \RuntimeException('your server said no');
                }

                return "dtxp_{$fetches}";
            },
        );
        try {
            $client->analyze('hi');
            self::fail('expected an error');
        } catch (\RuntimeException $error) {
            self::assertSame('your server said no', $error->getMessage());
        }
        self::refusal(static fn () => $client->analyze('hi'));

        // The second call asked for a key of its own instead of sending the dead one again.
        self::assertSame(4, $fetches);
        self::assertSame(
            ['Bearer dtxp_1', 'Bearer dtxp_3', 'Bearer dtxp_4'],
            self::authorizationsSent('client_mode_fixed_key_expired'),
        );
    }

    public function testRaisesAnExpiredFixedKeyAsAnAuthenticationException(): void
    {
        $client = new Client(
            baseUrl: \conformanceServerUrl() . '/case/client_mode_fixed_key_expired',
            mode: 'client',
            publishableKey: 'dtxp_fixed',
        );
        $error = self::refusal(static fn () => $client->analyze('hi'));

        self::assertInstanceOf(AuthenticationException::class, $error);
        self::assertSame('publishable_key_expired', $error->errorCode);
    }

    public function testSubmitIsNeverAnsweredFromTheCacheAndNeverFillsIt(): void
    {
        // A result in the cache is not an answer to submit: the call must reach the API. This
        // case answers every request with scores, which to submit is an unexpected response.
        self::control('DELETE', 'success');
        $client = new Client('dtx_k', \conformanceServerUrl() . '/case/success');
        $client->analyze('hello');
        foreach ([1, 2] as $_) {
            self::assertSame(
                'unexpected_response',
                self::refusal(static fn () => $client->submit('hello', 'production'))->errorCode,
            );
        }
        self::assertEquals(
            [['text' => 'hello'], ['text' => 'hello', 'environment' => 'production'], ['text' => 'hello', 'environment' => 'production']],
            self::bodiesSent('success'),
        );

        // And a submission is not a result: analyze of a text only submitted still asks. This
        // case answers every request with a 202, which to analyze is an unexpected response.
        self::control('DELETE', 'submit_success');
        $client = new Client('dtx_k', \conformanceServerUrl() . '/case/submit_success');
        $first = $client->submit('another', 'production');
        self::assertSame('pending', $first->status);
        self::assertSame('production', $first->environment);
        self::assertEquals($first, $client->submit('another', 'production'));
        self::assertSame(
            'unexpected_response',
            self::refusal(static fn () => $client->analyze('another'))->errorCode,
        );
        self::assertEquals(
            [['text' => 'another', 'environment' => 'production'], ['text' => 'another', 'environment' => 'production'], ['text' => 'another']],
            self::bodiesSent('submit_success'),
        );
    }

    public function testSubmitNeverReadsOrWritesAStore(): void
    {
        $store = new class () implements \DetoxifySh\CacheStore {
            public int $calls = 0;

            public function get(string $key): ?string
            {
                $this->calls++;

                return null;
            }

            public function set(string $key, string $value, int $ttlSeconds): void
            {
                $this->calls++;
            }
        };
        self::control('DELETE', 'submit_success');
        $client = new Client('dtx_k', \conformanceServerUrl() . '/case/submit_success', cache: $store);
        $client->submit('hello', 'production');
        $client->submitLarge('hello', 'production');
        // Nor does a result fetched: it is asked for each time.
        $fetching = new Client('dtx_k', \conformanceServerUrl() . '/case/get_result_completed', cache: $store);
        self::assertEquals($fetching->getResult('abc'), $fetching->getResult('abc'));
        self::assertSame(0.0007, $fetching->getResult('abc')->result?->scores->toxicity);

        self::assertSame(0, $store->calls);
    }

    public function testAsksForAResultWithAGetAndNoBodyOrContentType(): void
    {
        self::control('DELETE', 'get_result_pending');
        $client = new Client('dtx_test', \conformanceServerUrl() . '/case/get_result_pending');
        $result = $client->getResult('abc');

        self::assertSame(\DetoxifySh\AsyncResult::PENDING, $result->status);
        self::assertNull($result->result);
        self::assertNull($result->error);
        $requests = json_decode(self::control('GET', 'get_result_pending'), true);
        self::assertCount(1, $requests);
        self::assertSame('GET', $requests[0]['method']);
        self::assertSame('/v1/results/abc', $requests[0]['path']);
        self::assertSame('', $requests[0]['body']);
        self::assertArrayNotHasKey('content-type', $requests[0]['headers']);
        self::assertArrayNotHasKey('content-length', $requests[0]['headers']);
        self::assertSame('Bearer dtx_test', $requests[0]['headers']['authorization']);
    }

    public function testRefusesACallThatNamesNoEnvironmentOrNoIdOrTextThatIsNotUtf8BeforeSending(): void
    {
        self::control('DELETE', 'submit_success');
        $client = new Client('dtx_k', \conformanceServerUrl() . '/case/submit_success');
        foreach ([
            static fn () => $client->submit('hello', ''),
            static fn () => $client->submitLarge('hello', ''),
            static fn () => $client->submit("\xff\xfe", 'production'),
            static fn () => $client->submitLarge("\xff\xfe", 'production'),
            static fn () => $client->submit('hello', "\xff\xfe"),
            static fn () => $client->getResult(''),
            static fn () => $client->waitForResult(''),
        ] as $attempt) {
            try {
                $attempt();
                self::fail('expected a refusal');
            } catch (\InvalidArgumentException) {
                // What a bad argument is in this client.
            }
        }
        // An empty model is a mistake in the setup here as it is for analyze.
        self::assertSame(
            'invalid_configuration',
            self::refusal(static fn () => $client->submit('hello', 'production', model: ''))->errorCode,
        );
        self::assertSame([], json_decode(self::control('GET', 'submit_success'), true));
    }

    public function testSaysHowLongItWaitedWhenItGivesUpAndStopsWhenItsSleepThrows(): void
    {
        self::control('DELETE', 'get_result_pending');
        $delays = [];
        $client = new Client(
            'dtx_k',
            \conformanceServerUrl() . '/case/get_result_pending',
            sleep: static function (float $seconds) use (&$delays): void {
                $delays[] = $seconds;
            },
        );
        $error = self::refusal(static fn () => $client->waitForResult('abc', 1.0));

        self::assertSame(DetoxifyException::class, $error::class);
        self::assertSame('wait_timeout', $error->errorCode);
        self::assertNull($error->status);
        self::assertStringContainsString('0.5 seconds', $error->getMessage());
        self::assertSame([0.5], $delays);
        self::assertCount(2, json_decode(self::control('GET', 'get_result_pending'), true));

        // No time to wait at all is one ask and no wait.
        $delays = [];
        self::assertStringContainsString(
            'after 0 seconds',
            self::refusal(static fn () => $client->waitForResult('abc', 0.0))->getMessage(),
        );
        self::assertSame([], $delays);

        // PHP has no cancellation; what the sleep throws ends the wait, and nothing more is sent.
        self::control('DELETE', 'get_result_pending');
        $stopping = new Client(
            'dtx_k',
            \conformanceServerUrl() . '/case/get_result_pending',
            sleep: static fn (float $seconds) => throw new \RuntimeException('enough'),
        );
        try {
            $stopping->waitForResult('abc');
            self::fail('expected the wait to end');
        } catch (\RuntimeException $stopped) {
            self::assertSame('enough', $stopped->getMessage());
        }
        self::assertCount(1, json_decode(self::control('GET', 'get_result_pending'), true));
    }

    public function testMintingIsNeverCachedAndPassesADeviceKeysThumbprintThrough(): void
    {
        self::control('DELETE', 'mint_publishable_key');
        $client = new Client('dtx_k', \conformanceServerUrl() . '/case/mint_publishable_key');
        $thumbprint = '0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I';
        $first = $client->createPublishableKey(deviceKey: $thumbprint);
        $client->createPublishableKey(deviceKey: $thumbprint);

        self::assertSame($thumbprint, $first->deviceKey);
        $requests = json_decode(self::control('GET', 'mint_publishable_key'), true);
        self::assertSame(
            [['device_key' => $thumbprint], ['device_key' => $thumbprint]],
            array_map(static fn (array $request) => json_decode($request['body'], true), $requests),
        );
    }
}
