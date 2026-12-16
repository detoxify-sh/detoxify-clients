<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\Cache\RedisStore;
use DetoxifySh\Cache\SqlStore;
use DetoxifySh\Client;
use PHPUnit\Framework\TestCase;

/**
 * Just enough of Redis's protocol to stand where phpredis or Predis would: this library's tests
 * depend on neither. Like phpredis it answers false for no value.
 */
final class SocketRedis
{
    /** @var resource */
    private $socket;

    public function __construct(string $url)
    {
        $parts = parse_url($url);
        $host = is_array($parts) ? ($parts['host'] ?? '127.0.0.1') : '127.0.0.1';
        $port = is_array($parts) ? ($parts['port'] ?? 6379) : 6379;
        $socket = stream_socket_client("tcp://{$host}:{$port}", $code, $message, 2.0);
        if ($socket === false) {
            throw new \RuntimeException("Redis could not be reached: {$message}");
        }
        stream_set_timeout($socket, 2);
        $this->socket = $socket;
        if (is_array($parts) && isset($parts['pass'])) {
            $this->command('AUTH', ...(isset($parts['user']) ? [$parts['user'], $parts['pass']] : [$parts['pass']]));
        }
    }

    public function get(string $key): string|false
    {
        $value = $this->command('GET', $key);

        return is_string($value) ? $value : false;
    }

    public function setex(string $key, int $seconds, string $value): bool
    {
        return $this->command('SETEX', $key, (string) $seconds, $value) === 'OK';
    }

    public function command(string ...$arguments): string|int|null
    {
        $request = '*' . count($arguments) . "\r\n";
        foreach ($arguments as $argument) {
            $request .= '$' . strlen($argument) . "\r\n{$argument}\r\n";
        }
        fwrite($this->socket, $request);
        $line = rtrim((string) fgets($this->socket), "\r\n");
        $rest = substr($line, 1);

        switch ($line[0] ?? '') {
            case '+':
                return $rest;
            case ':':
                return (int) $rest;
            case '$':
                if ((int) $rest < 0) {
                    return null;
                }
                $value = (string) stream_get_contents($this->socket, (int) $rest + 2);

                return substr($value, 0, -2);
            default:
                throw new \RuntimeException("Redis answered: {$line}");
        }
    }
}

/**
 * The adapters against real stores. Each test runs only when its variable names one:
 * DETOXIFY_TEST_REDIS_URL, DETOXIFY_TEST_POSTGRES_URL, DETOXIFY_TEST_MYSQL_URL.
 */
final class RealStoresTest extends TestCase
{
    private static function urlFrom(string $variable): string
    {
        $url = getenv($variable);
        if (!is_string($url) || $url === '') {
            self::markTestSkipped("{$variable} is not set.");
        }

        return $url;
    }

    /** A PDO connection for a URL such as postgres://user:password@host:5432/database. */
    private static function pdo(string $url, string $driver, int $defaultPort): \PDO
    {
        if (!in_array($driver, \PDO::getAvailableDrivers(), true)) {
            self::markTestSkipped("pdo_{$driver} is not installed.");
        }
        $parts = parse_url($url);
        self::assertIsArray($parts);

        return new \PDO(
            sprintf(
                '%s:host=%s;port=%d;dbname=%s',
                $driver,
                $parts['host'] ?? 'localhost',
                $parts['port'] ?? $defaultPort,
                ltrim($parts['path'] ?? '', '/'),
            ),
            isset($parts['user']) ? rawurldecode($parts['user']) : null,
            isset($parts['pass']) ? rawurldecode($parts['pass']) : null,
            [\PDO::ATTR_ERRMODE => \PDO::ERRMODE_EXCEPTION],
        );
    }

    /** Everything a SQL store does, in a table of its own, dropped afterwards. */
    public static function exerciseSql(\PDO $pdo, string $dialect): void
    {
        $table = 'detoxify_cache_test_' . bin2hex(random_bytes(6));
        $now = 1_000_000;
        $clock = static function () use (&$now): int {
            return $now;
        };
        $store = new SqlStore($pdo, $dialect, $table, clock: $clock);
        $key = Client::cacheKey('https://api.example.test', bin2hex(random_bytes(8)));
        $other = Client::cacheKey('https://api.example.test', bin2hex(random_bytes(8)));
        $count = static function () use ($pdo, $table): int {
            $rows = $pdo->query("SELECT COUNT(*) FROM {$table}");
            self::assertNotFalse($rows);

            return (int) $rows->fetchColumn();
        };

        try {
            $store->createTable();
            $store->createTable();

            self::assertNull($store->get($key));
            $store->set($key, '{"model":"original"}', 60);
            self::assertSame('{"model":"original"}', $store->get($key));
            self::assertNull($store->get($other));

            // A second set replaces the first, and its time.
            $now += 30;
            $store->set($key, 'naïve — 日本語 😀', 60);
            self::assertSame('naïve — 日本語 😀', $store->get($key));
            self::assertSame(1, $count());
            $now += 59;
            self::assertSame('naïve — 日本語 😀', $store->get($key));
            $now += 1;
            self::assertNull($store->get($key));

            // A row past its time is not read, and stays until it is purged.
            $store->set($other, 'fresh', 60);
            self::assertSame(2, $count());
            $store->purgeExpired();
            self::assertSame(1, $count());
            self::assertSame('fresh', $store->get($other));

            // The store's own lifetime replaces the client's.
            $short = new SqlStore($pdo, $dialect, $table, ttlSeconds: 5, clock: $clock);
            $short->set($key, 'short', 21600);
            $now += 4;
            self::assertSame('short', $short->get($key));
            $now += 1;
            self::assertNull($short->get($key));

            // And a client keeps its results there, under the shared key.
            $base = \conformanceServerUrl() . '/case/success';
            $text = 'a real store ' . bin2hex(random_bytes(8));
            $failed = static fn (\Throwable $error) => self::fail($error->getMessage());
            $real = new SqlStore($pdo, $dialect, $table);
            StoreTest::control('DELETE', 'success');
            $first = (new Client(null, $base, cache: $real, onCacheError: $failed))->analyze($text);
            $again = (new Client(null, $base, cache: $real, onCacheError: $failed))->analyze($text);
            self::assertEquals($first, $again);
            self::assertSame([$text], StoreTest::textsSent('success'));
            self::assertNotNull($real->get(Client::cacheKey($base, $text)));
        } finally {
            $pdo->exec("DROP TABLE IF EXISTS {$table}");
        }
    }

    public function testSqlStoreAgainstPostgres(): void
    {
        self::exerciseSql(self::pdo(self::urlFrom('DETOXIFY_TEST_POSTGRES_URL'), 'pgsql', 5432), 'postgres');
    }

    public function testSqlStoreAgainstMysqlOrMariaDb(): void
    {
        self::exerciseSql(self::pdo(self::urlFrom('DETOXIFY_TEST_MYSQL_URL'), 'mysql', 3306), 'mysql');
    }

    /** @param object $redis A client with get and setex. */
    private static function exerciseRedis(object $redis, SocketRedis $check): void
    {
        $key = Client::cacheKey('https://api.example.test', bin2hex(random_bytes(8)));
        try {
            $store = new RedisStore($redis);
            self::assertNull($store->get($key));
            $store->set($key, 'naïve — 日本語 😀', 60);
            self::assertSame('naïve — 日本語 😀', $store->get($key));
            $ttl = $check->command('TTL', $key);
            self::assertGreaterThan(50, $ttl);
            self::assertLessThanOrEqual(60, $ttl);

            (new RedisStore($redis, ttlSeconds: 5))->set($key, 'short', 21600);
            self::assertSame('short', $store->get($key));
            self::assertLessThanOrEqual(5, $check->command('TTL', $key));
        } finally {
            $check->command('DEL', $key);
        }

        $base = \conformanceServerUrl() . '/case/success';
        $text = 'a real store ' . bin2hex(random_bytes(8));
        $failed = static fn (\Throwable $error) => self::fail($error->getMessage());
        try {
            StoreTest::control('DELETE', 'success');
            $first = (new Client(null, $base, cache: new RedisStore($redis), onCacheError: $failed))->analyze($text);
            $again = (new Client(null, $base, cache: new RedisStore($redis), onCacheError: $failed))->analyze($text);
            self::assertEquals($first, $again);
            self::assertSame([$text], StoreTest::textsSent('success'));
            $ttl = $check->command('TTL', Client::cacheKey($base, $text));
            self::assertGreaterThan(21000, $ttl);
            self::assertLessThanOrEqual(21600, $ttl);
        } finally {
            $check->command('DEL', Client::cacheKey($base, $text));
        }
    }

    public function testRedisStoreAgainstRedis(): void
    {
        $url = self::urlFrom('DETOXIFY_TEST_REDIS_URL');
        self::exerciseRedis(new SocketRedis($url), new SocketRedis($url));
    }

    public function testRedisStoreAgainstRedisThroughPhpredis(): void
    {
        $url = self::urlFrom('DETOXIFY_TEST_REDIS_URL');
        if (!extension_loaded('redis')) {
            self::markTestSkipped('The redis extension is not installed.');
        }
        $parts = parse_url($url);
        self::assertIsArray($parts);
        $redis = new \Redis();
        $redis->connect($parts['host'] ?? '127.0.0.1', $parts['port'] ?? 6379, 2.0);
        if (isset($parts['pass'])) {
            $redis->auth(isset($parts['user']) ? [$parts['user'], $parts['pass']] : $parts['pass']);
        }
        self::exerciseRedis($redis, new SocketRedis($url));
    }

    public function testRedisStoreAgainstRedisThroughPredis(): void
    {
        $url = self::urlFrom('DETOXIFY_TEST_REDIS_URL');
        if (!class_exists('Predis\Client')) {
            self::markTestSkipped('Predis is not installed.');
        }
        self::exerciseRedis(new \Predis\Client($url), new SocketRedis($url));
    }
}
