<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\Cache\Psr16Store;
use DetoxifySh\Cache\RedisStore;
use DetoxifySh\Cache\SqlStore;
use DetoxifySh\Client;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** The shape of the phpredis extension's client: real methods, false for no value. */
final class FakePhpRedis
{
    /** @var array<string, array{string, int}> */
    public array $kept = [];
    public bool $refuse = false;

    public function get(string $key): string|false
    {
        return $this->kept[$key][0] ?? false;
    }

    public function setex(string $key, int $seconds, string $value): bool
    {
        if ($this->refuse) {
            return false;
        }
        $this->kept[$key] = [$value, $seconds];

        return true;
    }
}

/** The shape of Predis: every command through __call, null for no value, an object for OK. */
final class FakePredis
{
    /** @var array<string, array{string, int}> */
    public array $kept = [];

    /** @param list<mixed> $arguments */
    public function __call(string $command, array $arguments): mixed
    {
        if (strtolower($command) === 'get') {
            return $this->kept[$arguments[0]][0] ?? null;
        }
        if (strtolower($command) === 'setex') {
            $this->kept[$arguments[0]] = [$arguments[2], $arguments[1]];

            return new \stdClass();
        }
        throw new \BadMethodCallException($command);
    }
}

/** The shape of a PSR-16 cache, refusing the keys PSR-16 lets a cache refuse. */
final class FakePsr16
{
    /** @var array<string, array{mixed, mixed}> */
    public array $kept = [];

    public function get(string $key, mixed $default = null): mixed
    {
        self::check($key);

        return $this->kept[$key][0] ?? $default;
    }

    public function set(string $key, mixed $value, null|int|\DateInterval $ttl = null): bool
    {
        self::check($key);
        $this->kept[$key] = [$value, $ttl];

        return true;
    }

    private static function check(string $key): void
    {
        if (preg_match('/^[A-Za-z0-9_.]+\z/', $key) !== 1) {
            throw new \InvalidArgumentException("not a PSR-16 key: {$key}");
        }
    }
}

/** A PDO that records what it is asked to prepare, and runs none of it. */
final class RecordingPdo extends \PDO
{
    /** @var list<string> */
    public array $prepared = [];
    public RecordingStatement $statement;

    public function __construct()
    {
        parent::__construct('sqlite::memory:');
        $this->statement = new RecordingStatement();
    }

    /** @param array<mixed> $options */
    public function prepare(string $query, array $options = []): \PDOStatement|false
    {
        $this->prepared[] = $query;
        $this->statement->bound = [];

        return $this->statement;
    }
}

final class RecordingStatement extends \PDOStatement
{
    /** @var array<int|string, array{mixed, int}> */
    public array $bound = [];

    public function bindValue(string|int $param, mixed $value, int $type = \PDO::PARAM_STR): bool
    {
        $this->bound[$param] = [$value, $type];

        return true;
    }

    /** @param array<mixed>|null $params */
    public function execute(?array $params = null): bool
    {
        return true;
    }

    public function fetchColumn(int $column = 0): mixed
    {
        return false;
    }

    public function closeCursor(): bool
    {
        return true;
    }
}

final class AdaptersTest extends TestCase
{
    private const KEY = 'detoxify:v1:718e45e4f5aa6ef644a89be5211a8cf2c4495b1398f429c1bf33afa7fe90cbdf';

    /** @return array<string, array{object}> */
    public static function redisClients(): array
    {
        return ['phpredis' => [new FakePhpRedis()], 'Predis' => [new FakePredis()]];
    }

    #[DataProvider('redisClients')]
    public function testRedisStoreGetsAndSetsWithTheClientsLifetime(FakePhpRedis|FakePredis $redis): void
    {
        $store = new RedisStore($redis);
        self::assertNull($store->get(self::KEY));
        $store->set(self::KEY, '{"a":1}', 21600);
        self::assertSame('{"a":1}', $store->get(self::KEY));
        self::assertSame([self::KEY => ['{"a":1}', 21600]], $redis->kept);
    }

    #[DataProvider('redisClients')]
    public function testRedisStoreUsesItsOwnLifetimeWhenGivenOne(FakePhpRedis|FakePredis $redis): void
    {
        (new RedisStore($redis, ttlSeconds: 60))->set(self::KEY, 'v', 21600);
        self::assertSame(60, $redis->kept[self::KEY][1]);
    }

    public function testRedisStoreSaysWhenAValueWasNotKept(): void
    {
        $redis = new FakePhpRedis();
        $redis->refuse = true;
        $this->expectException(\RuntimeException::class);
        (new RedisStore($redis))->set(self::KEY, 'v', 60);
    }

    public function testRedisStoreRefusesWhatIsNotARedisClient(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        new RedisStore(new \stdClass());
    }

    public function testRedisStoreRefusesALifetimeUnderASecond(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        new RedisStore(new FakePhpRedis(), ttlSeconds: 0);
    }

    public function testPsr16StoreWritesTheKeysColonsAsDots(): void
    {
        $cache = new FakePsr16();
        $store = new Psr16Store($cache);
        self::assertNull($store->get(self::KEY));
        $store->set(self::KEY, 'v', 21600);
        self::assertSame('v', $store->get(self::KEY));
        self::assertSame([strtr(self::KEY, ':', '.') => ['v', 21600]], $cache->kept);

        (new Psr16Store($cache, ttlSeconds: 30))->set(self::KEY, 'w', 21600);
        self::assertSame(['w', 30], $cache->kept[strtr(self::KEY, ':', '.')]);
    }

    public function testPsr16StoreAnswersNothingForWhatIsNotAString(): void
    {
        $cache = new FakePsr16();
        $cache->kept[strtr(self::KEY, ':', '.')] = [['an' => 'array'], null];
        self::assertNull((new Psr16Store($cache))->get(self::KEY));
    }

    public function testPsr16StoreRefusesWhatIsNotACache(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        new Psr16Store(new \stdClass());
    }

    /** @return array<string, array{string}> */
    public static function dialects(): array
    {
        $named = [];
        foreach (StoreTest::spec()['sql']['dialects'] as $dialect) {
            $named[$dialect] = [$dialect];
        }

        return $named;
    }

    public function testTheDialectsAreTheSpecs(): void
    {
        $sql = StoreTest::spec()['sql'];
        self::assertSame($sql['dialects'], [SqlStore::POSTGRES, SqlStore::MYSQL, SqlStore::SQLITE]);
        self::assertSame($sql['table'], SqlStore::DEFAULT_TABLE);
    }

    #[DataProvider('dialects')]
    public function testSqlStoreSendsExactlyTheSpecsStatements(string $dialect): void
    {
        $sql = StoreTest::spec()['sql'];
        foreach ([null, 'my_cache_2'] as $table) {
            $named = static fn (string $statement): string => str_replace('{table}', $table ?? $sql['table'], $statement);
            $expected = [
                'createTable' => $named($sql['createTable']),
                'get' => $named($sql['get']),
                'set' => $named($sql['set'][$dialect]),
                'purge' => $named($sql['purge']),
            ];
            self::assertSame(
                $expected,
                $table === null ? SqlStore::statements($dialect) : SqlStore::statements($dialect, $table),
            );

            $pdo = new RecordingPdo();
            $store = $table === null
                ? new SqlStore($pdo, $dialect, clock: static fn (): int => 1000)
                : new SqlStore($pdo, $dialect, $table, clock: static fn (): int => 1000);

            self::assertNull($store->get('k'));
            self::assertSame([1 => ['k', \PDO::PARAM_STR], 2 => [1000, \PDO::PARAM_INT]], $pdo->statement->bound);
            $store->set('k', 'v', 60);
            self::assertSame(
                [1 => ['k', \PDO::PARAM_STR], 2 => ['v', \PDO::PARAM_STR], 3 => [1060, \PDO::PARAM_INT]],
                $pdo->statement->bound,
            );
            $store->purgeExpired();
            self::assertSame([1 => [1000, \PDO::PARAM_INT]], $pdo->statement->bound);
            $store->createTable();
            self::assertSame([], $pdo->statement->bound);
            self::assertSame(
                [$expected['get'], $expected['set'], $expected['purge'], $expected['createTable']],
                $pdo->prepared,
            );
        }
    }

    public function testSqlStoreUsesItsOwnLifetimeWhenGivenOne(): void
    {
        $pdo = new RecordingPdo();
        (new SqlStore($pdo, 'mysql', ttlSeconds: 5, clock: static fn (): int => 1000))->set('k', 'v', 21600);
        self::assertSame([1005, \PDO::PARAM_INT], $pdo->statement->bound[3]);
    }

    /** @return array<string, array{string}> */
    public static function badTables(): array
    {
        $named = [];
        foreach (['', '1abc', 'a-b', 'a b', 'a.b', 'a;DROP TABLE x', 'a"b', "a'b", '`a`', "abc\n", 'café'] as $table) {
            $named[json_encode($table, JSON_THROW_ON_ERROR)] = [$table];
        }

        return $named;
    }

    #[DataProvider('badTables')]
    public function testSqlStoreRefusesATableThatIsNotAPlainName(string $table): void
    {
        $this->expectException(\InvalidArgumentException::class);
        new SqlStore(new RecordingPdo(), 'sqlite', $table);
    }

    public function testSqlStoreRefusesAnUnknownDialectAndABadLifetime(): void
    {
        try {
            new SqlStore(new RecordingPdo(), 'oracle');
            self::fail('expected a refusal');
        } catch (\InvalidArgumentException) {
        }
        $this->expectException(\InvalidArgumentException::class);
        new SqlStore(new RecordingPdo(), 'sqlite', ttlSeconds: 0);
    }

    public function testSqlStoreFailsWhereAConnectionAnswersFalse(): void
    {
        $pdo = new \PDO('sqlite::memory:', options: [\PDO::ATTR_ERRMODE => \PDO::ERRMODE_SILENT]);
        $this->expectException(\RuntimeException::class);
        // No table has been made.
        (new SqlStore($pdo, 'sqlite'))->get('k');
    }

    public function testSqlStoreNeverCreatesItsTableUnasked(): void
    {
        $pdo = new \PDO('sqlite::memory:');
        $store = new SqlStore($pdo, 'sqlite');
        try {
            $store->set('k', 'v', 60);
            self::fail('expected no table');
        } catch (\PDOException) {
        }
        $store->createTable();
        $store->createTable();
        $store->set('k', 'v', 60);
        self::assertSame('v', $store->get('k'));
    }

    public function testSqlStoreAgainstSqlite(): void
    {
        if (!in_array('sqlite', \PDO::getAvailableDrivers(), true)) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }
        RealStoresTest::exerciseSql(new \PDO('sqlite::memory:'), 'sqlite');
    }

    public function testAClientKeepsItsResultsInSqlite(): void
    {
        if (!in_array('sqlite', \PDO::getAvailableDrivers(), true)) {
            self::markTestSkipped('pdo_sqlite is not installed.');
        }
        $pdo = new \PDO('sqlite::memory:');
        $store = new SqlStore($pdo, 'sqlite');
        $store->createTable();
        $base = \conformanceServerUrl() . '/case/success';
        $text = 'kept in sqlite ' . bin2hex(random_bytes(8));
        $failed = static fn (\Throwable $error) => self::fail($error->getMessage());

        StoreTest::control('DELETE', 'success');
        $first = (new Client(null, $base, cache: $store, onCacheError: $failed))->analyze($text);
        $second = new Client(null, $base, cache: new SqlStore($pdo, 'sqlite'), onCacheError: $failed);
        self::assertEquals($first, $second->analyze($text));
        self::assertSame([$text], StoreTest::textsSent('success'));

        $rows = $pdo->query('SELECT cache_key, cache_value FROM detoxify_cache');
        self::assertNotFalse($rows);
        $all = $rows->fetchAll(\PDO::FETCH_NUM);
        self::assertSame([Client::cacheKey($base, $text)], array_column($all, 0));
        self::assertStringNotContainsString('kept in sqlite', json_encode($all, JSON_THROW_ON_ERROR));
    }
}
