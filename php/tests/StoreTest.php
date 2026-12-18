<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\AnalyzeResult;
use DetoxifySh\CacheStore;
use DetoxifySh\Client;
use DetoxifySh\Exception\InvalidRequestException;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** A store in an array, which can be told to fail or to be slow. */
final class ArrayStore implements CacheStore
{
    /** @var array<string, string> */
    public array $values = [];
    /** @var list<array{string, string, int}> */
    public array $sets = [];
    public int $gets = 0;
    public ?\Throwable $failGet = null;
    public ?\Throwable $failSet = null;
    public int $delayMicroseconds = 0;

    public function get(string $key): ?string
    {
        $this->gets++;
        usleep($this->delayMicroseconds);
        if ($this->failGet !== null) {
            throw $this->failGet;
        }

        return $this->values[$key] ?? null;
    }

    public function set(string $key, string $value, int $ttlSeconds): void
    {
        usleep($this->delayMicroseconds);
        if ($this->failSet !== null) {
            throw $this->failSet;
        }
        $this->sets[] = [$key, $value, $ttlSeconds];
        $this->values[$key] = $value;
    }
}

/** The client with a store for a cache, checked against conformance/cache.json. */
final class StoreTest extends TestCase
{
    /** @return array<string, mixed> */
    public static function spec(): array
    {
        return json_decode((string) file_get_contents(\CONFORMANCE . '/cache.json'), true, flags: JSON_THROW_ON_ERROR);
    }

    /** @return array<string, mixed> The body the conformance server answers the success case with. */
    private static function successBody(): array
    {
        $cases = json_decode((string) file_get_contents(\CONFORMANCE . '/cases.json'), true, flags: JSON_THROW_ON_ERROR);
        foreach ($cases['cases'] as $case) {
            if ($case['name'] === 'success') {
                return $case['responses'][0]['body'];
            }
        }
        self::fail('no success case');
    }

    public static function control(string $method, string $case): string
    {
        $curl = curl_init(\conformanceServerUrl() . "/_requests/{$case}");
        curl_setopt_array($curl, [CURLOPT_CUSTOMREQUEST => $method, CURLOPT_RETURNTRANSFER => true]);

        return (string) curl_exec($curl);
    }

    /** @return list<string> The texts the server was sent for the case. */
    public static function textsSent(string $case): array
    {
        $requests = json_decode(self::control('GET', $case), true);

        return array_map(
            static fn (array $request): string => json_decode($request['body'], true)['text'],
            is_array($requests) ? $requests : [],
        );
    }

    private static function baseUrl(string $case): string
    {
        return \conformanceServerUrl() . "/case/{$case}";
    }

    /** @param array<string, mixed> $options */
    private static function clientFor(string $case, CacheStore $store, array $options = []): Client
    {
        self::control('DELETE', $case);

        return new Client(null, self::baseUrl($case), ...$options, cache: $store);
    }

    /** @return array<string, mixed> */
    private static function plain(AnalyzeResult $result): array
    {
        return ['model' => $result->model, 'scores' => $result->scores->toArray()];
    }

    public function testTheSharedConstantsAreTheSpecs(): void
    {
        $spec = self::spec();
        self::assertSame($spec['keyPrefix'], Client::CACHE_KEY_PREFIX);
        self::assertSame($spec['modelKeyPrefix'], Client::MODEL_CACHE_KEY_PREFIX);
        self::assertSame($spec['ttlSeconds'], Client::CACHE_TTL_SECONDS);
        self::assertSame($spec['timeoutMs'], (int) round(Client::DEFAULT_CACHE_TIMEOUT * 1000));
        self::assertSame(Client::DEFAULT_CACHE_TIMEOUT, (new Client(null))->cacheTimeout);
    }

    public function testMakesTheSharedKeys(): void
    {
        $keys = self::spec()['keys'];
        self::assertNotEmpty($keys);
        foreach ($keys as $example) {
            self::assertSame($example['key'], Client::cacheKey($example['baseUrl'], $example['text']));
            self::assertSame($example['key'], Client::cacheKey($example['baseUrl'] . '//', $example['text']));
        }
    }

    public function testMakesTheSharedKeysOfARequestThatNamesAModel(): void
    {
        $keys = self::spec()['modelKeys'];
        self::assertNotEmpty($keys);
        foreach ($keys as $example) {
            self::assertSame($example['key'], Client::cacheKey($example['baseUrl'], $example['text'], $example['model']));
            self::assertSame($example['key'], Client::cacheKey($example['baseUrl'] . '//', $example['text'], $example['model']));
        }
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

    public function testKeepsANamedModelsResultsUnderKeysOfTheirOwnAndNoModelsWhereTheyWere(): void
    {
        $store = new ArrayStore();
        $client = self::clientFor('success', $store);
        $base = self::baseUrl('success');

        // Each twice: the second is answered by the store, from an entry of its own.
        foreach ([1, 2] as $_) {
            $client->analyze('hello');
            $client->analyze('hello', model: 'textdetox');
            $client->analyze('hello', 'original');
        }

        self::assertEquals(
            [['text' => 'hello'], ['text' => 'hello', 'model' => 'textdetox'], ['text' => 'hello', 'model' => 'original']],
            self::bodiesSent('success'),
        );
        self::assertSame(
            [
                Client::cacheKey($base, 'hello'),
                Client::cacheKey($base, 'hello', 'textdetox'),
                Client::cacheKey($base, 'hello', 'original'),
            ],
            array_column($store->sets, 0),
        );
        $spec = self::spec();
        self::assertSame(
            [$spec['keyPrefix'], $spec['modelKeyPrefix'], $spec['modelKeyPrefix']],
            array_map(static fn (string $key): string => substr($key, 0, 12), array_keys($store->values)),
        );
        self::assertCount(3, array_unique(array_keys($store->values)));
    }

    public function testTheClientsOwnModelIsInTheKeyToo(): void
    {
        $store = new ArrayStore();
        self::control('DELETE', 'model_of_client');
        $client = new Client(null, self::baseUrl('model_of_client'), cache: $store, model: 'textdetox');
        $client->analyze('hello');

        self::assertSame([Client::cacheKey($client->baseUrl, 'hello', 'textdetox')], array_keys($store->values));
    }

    /** @return array<string, array{string, string}> A case, and what its answer is kept as. */
    public static function modelAnswers(): array
    {
        return [
            'one score' => ['model_of_client', '{"model":"textdetox","scores":{"toxicity":0.0012}}'],
            // In the API's order, without what the client does not know or cannot read.
            'some scores' => ['model_unknown_to_client', '{"model":"a-later-model","scores":{"toxicity":0.4,"insult":0.3}}'],
        ];
    }

    #[DataProvider('modelAnswers')]
    public function testKeepsOnlyTheScoresAResultHas(string $case, string $kept): void
    {
        $store = new ArrayStore();
        $client = self::clientFor($case, $store);
        $fetched = $client->analyze('hello', 'textdetox');

        self::assertSame([$kept], array_values($store->values));
        // And reads it back as the same result, without calling again.
        self::assertEquals($fetched, $client->analyze('hello', 'textdetox'));
        self::assertCount(1, self::bodiesSent($case));
    }

    public function testReadsTheSharedValuesWithoutCallingTheApi(): void
    {
        $values = self::spec()['values'];
        self::assertNotEmpty($values);
        foreach ($values as $index => $example) {
            $store = new ArrayStore();
            $client = self::clientFor('success', $store);
            $store->values[Client::cacheKey($client->baseUrl, "text {$index}")] = $example['value'];

            self::assertEquals($example['result'], self::plain($client->analyze("text {$index}")));
            self::assertSame([], self::textsSent('success'));
            self::assertSame([], $store->sets);
        }
    }

    /** @return array<string, array{string}> */
    public static function invalidValues(): array
    {
        $named = [];
        foreach (self::spec()['invalidValues'] as $index => $value) {
            $named["#{$index} {$value}"] = [$value];
        }

        return $named;
    }

    #[DataProvider('invalidValues')]
    public function testAnInvalidValueIsAMissAndIsReplaced(string $value): void
    {
        $store = new ArrayStore();
        $client = self::clientFor('success', $store);
        $key = Client::cacheKey($client->baseUrl, 'hi');
        $store->values[$key] = $value;

        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertSame(['hi'], self::textsSent('success'));
        self::assertEquals(self::successBody(), json_decode($store->values[$key], true));
    }

    public function testKeepsAResultInTheStoreAsTheApisJsonAndNeverTheText(): void
    {
        $store = new ArrayStore();
        $client = self::clientFor('success', $store);
        $text = 'a text nobody else should read';
        $client->analyze($text);

        self::assertCount(1, $store->sets);
        [$key, $value, $ttl] = $store->sets[0];
        self::assertSame(Client::cacheKey(self::baseUrl('success'), $text), $key);
        self::assertSame(21600, $ttl);
        $decoded = json_decode($value, true);
        self::assertEquals(self::successBody(), $decoded);
        self::assertSame(['model', 'scores'], array_keys($decoded));
        self::assertSame(
            ['toxicity', 'severe_toxicity', 'obscene', 'threat', 'insult', 'identity_attack'],
            array_keys($decoded['scores']),
        );
        // Compact: no space or line break outside a string.
        self::assertSame(json_encode(json_decode($value)), $value);
        self::assertStringNotContainsString($text, $key . $value);
        self::assertStringNotContainsString('nobody', serialize($store));
    }

    public function testTwoClientsShareAHitAndNothingIsKeptInMemory(): void
    {
        $store = new ArrayStore();
        $first = self::clientFor('success', $store);
        $second = new Client(null, self::baseUrl('success') . '/', cache: $store, mode: Client::MODE_CLIENT);

        $fetched = $first->analyze('hi');
        self::assertEquals($fetched, $second->analyze('hi'));
        self::assertEquals($fetched, $first->analyze('hi'));
        self::assertSame(['hi'], self::textsSent('success'));
        self::assertCount(1, $store->sets);

        // With the store emptied the first client has nothing of its own to answer from.
        $store->values = [];
        $first->analyze('hi');
        self::assertSame(['hi', 'hi'], self::textsSent('success'));
    }

    public function testAnotherAddressIsAnotherKey(): void
    {
        $store = new ArrayStore();
        self::clientFor('success', $store)->analyze('hi');
        self::clientFor('retry_after_then_success', $store, ['sleep' => static fn (float $s) => null])->analyze('hi');
        self::assertCount(2, $store->values);
    }

    public function testDoesNotKeepAnError(): void
    {
        $store = new ArrayStore();
        $client = self::clientFor('error_invalid_request', $store);
        foreach ([1, 2] as $_) {
            try {
                $client->analyze('hi');
                self::fail('expected an error');
            } catch (InvalidRequestException) {
            }
        }
        self::assertSame(['hi', 'hi'], self::textsSent('error_invalid_request'));
        self::assertSame([], $store->sets);
        self::assertSame(2, $store->gets);
    }

    public function testAStoreThatThrowsNeverFailsACall(): void
    {
        $heard = [];
        $store = new ArrayStore();
        $store->failGet = new \RuntimeException('get is down');
        $store->failSet = new \Error('set is down');
        $client = self::clientFor('success', $store, [
            'onCacheError' => static function (\Throwable $error, string $operation) use (&$heard): void {
                $heard[] = [$operation, $error->getMessage()];
            },
        ]);

        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertSame(['hi', 'hi'], self::textsSent('success'));
        self::assertSame(
            [['get', 'get is down'], ['set', 'set is down'], ['get', 'get is down'], ['set', 'set is down']],
            $heard,
        );
    }

    public function testAStoreThatThrowsIsSilentWithoutAHook(): void
    {
        $store = new ArrayStore();
        $store->failGet = new \RuntimeException('down');
        $store->failSet = new \RuntimeException('down');
        $this->expectOutputString('');
        self::assertEquals(self::successBody(), self::plain(self::clientFor('success', $store)->analyze('hi')));
    }

    public function testAHookThatThrowsDoesNotFailTheCall(): void
    {
        $store = new ArrayStore();
        $store->failGet = new \RuntimeException('down');
        $store->failSet = new \RuntimeException('down');
        $calls = 0;
        $client = self::clientFor('success', $store, [
            'onCacheError' => static function () use (&$calls): never {
                $calls++;
                throw new \LogicException('the hook is broken too');
            },
        ]);

        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertSame(2, $calls);
    }

    /**
     * What a store whose connection has a timeout does when it hangs: it throws when its time
     * is up, and the call goes on to the API.
     */
    public function testAStoreThatTimesOutIsAMissAndTheCallSucceeds(): void
    {
        $heard = [];
        $store = new class () implements CacheStore {
            public function get(string $key): ?string
            {
                usleep(20_000);
                throw new \RuntimeException('read timed out');
            }

            public function set(string $key, string $value, int $ttlSeconds): void
            {
                usleep(20_000);
                throw new \RuntimeException('write timed out');
            }
        };
        $client = self::clientFor('success', $store, [
            'onCacheError' => static function (\Throwable $error, string $operation) use (&$heard): void {
                $heard[] = $operation;
            },
        ]);

        $started = hrtime(true);
        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertLessThan(2.0, (hrtime(true) - $started) / 1e9);
        self::assertSame(['get', 'set'], $heard);
    }

    public function testACallSlowerThanTheLimitIsReported(): void
    {
        $heard = [];
        $store = new ArrayStore();
        $store->delayMicroseconds = 20_000;
        $client = self::clientFor('success', $store, [
            'cacheTimeout' => 0.005,
            'onCacheError' => static function (\Throwable $error, string $operation) use (&$heard): void {
                $heard[] = [$operation, $error->getMessage()];
            },
        ]);

        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertSame(['get', 'set'], array_column($heard, 0));
        self::assertStringContainsString('the limit is 0.005 s', $heard[0][1]);
        // PHP could not abandon the write, so it happened, and what a slow read answers is used.
        self::assertEquals(self::successBody(), self::plain($client->analyze('hi')));
        self::assertSame(['hi'], self::textsSent('success'));
    }

    public function testACallWithinTheLimitIsNotReported(): void
    {
        $store = new ArrayStore();
        $client = self::clientFor('success', $store, [
            'cacheTimeout' => 5.0,
            'onCacheError' => static fn () => self::fail('nothing failed'),
        ]);
        $client->analyze('hi');
        self::assertSame(5.0, $client->cacheTimeout);
        self::assertCount(1, $store->sets);
    }

    public function testRefusesALimitThatIsNotMoreThanZero(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        new Client(null, cache: new ArrayStore(), cacheTimeout: 0.0);
    }

    public function testEachSegmentOfALongTextHasAKeyOfItsOwn(): void
    {
        $store = new ArrayStore();
        $client = self::clientFor('success', $store);
        $text = str_repeat('One sentence of a long text. ', 600);
        $client->analyzeSegments($text);
        $sent = self::textsSent('success');

        self::assertGreaterThan(1, count($sent));
        self::assertSame(
            array_map(static fn (string $segment): string => Client::cacheKey($client->baseUrl, $segment), $sent),
            array_column($store->sets, 0),
        );
        $client->analyze($text);
        self::assertSame($sent, self::textsSent('success'));
    }

    public function testAPublishableKeyIsNeverKept(): void
    {
        $store = new ArrayStore();
        self::control('DELETE', 'mint_publishable_key_defaults');
        $client = new Client(
            'dtx_k',
            self::baseUrl('mint_publishable_key_defaults'),
            cache: $store,
        );
        $client->createPublishableKey();
        self::assertSame(0, $store->gets);
        self::assertSame([], $store->sets);
    }
}
