<?php

declare(strict_types=1);

namespace DetoxifySh\Cache;

use DetoxifySh\CacheStore;

/**
 * Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through a
 * PDO connection you already have:
 *
 *     $cache = new SqlStore($pdo, SqlStore::POSTGRES);
 *     $cache->createTable(); // once, or put SqlStore::statements(...)['createTable'] in a migration
 *     new Client(cache: $cache)
 *
 * The table is never created unasked. Rows past their time are never read; `purgeExpired()`
 * deletes them, and is meant for a scheduled job.
 */
final class SqlStore implements CacheStore
{
    public const POSTGRES = 'postgres';
    /** MariaDB too. */
    public const MYSQL = 'mysql';
    public const SQLITE = 'sqlite';

    public const DEFAULT_TABLE = 'detoxify_cache';

    private const UPSERT = [
        self::POSTGRES => 'ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, expires_at = EXCLUDED.expires_at',
        self::MYSQL => 'ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)',
        self::SQLITE => 'ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, expires_at = excluded.expires_at',
    ];

    /** @var array{createTable: string, get: string, set: string, purge: string} */
    private readonly array $sql;
    /** @var \Closure(): int */
    private readonly \Closure $clock;

    /**
     * @param string $dialect `'postgres'`, `'mysql'` (MariaDB too) or `'sqlite'`.
     * @param string $table The table's name: letters, digits and underscores.
     * @param int|null $ttlSeconds How long a result is kept, in place of the client's six hours.
     * @param (callable(): int)|null $clock Seconds since 1970. For tests; the default is `time()`.
     */
    public function __construct(
        private readonly \PDO $pdo,
        string $dialect,
        string $table = self::DEFAULT_TABLE,
        private readonly ?int $ttlSeconds = null,
        ?callable $clock = null,
    ) {
        $this->sql = self::statements($dialect, $table);
        if ($ttlSeconds !== null && $ttlSeconds < 1) {
            throw new \InvalidArgumentException('ttlSeconds must be 1 or more.');
        }
        $this->clock = $clock !== null ? \Closure::fromCallable($clock) : time(...);
    }

    /**
     * The statements the store sends, for a migration or a look at what it does. Values are `?`,
     * in order.
     *
     * @return array{createTable: string, get: string, set: string, purge: string}
     */
    public static function statements(string $dialect, string $table = self::DEFAULT_TABLE): array
    {
        $upsert = self::UPSERT[$dialect] ?? null;
        if ($upsert === null) {
            throw new \InvalidArgumentException("dialect must be 'postgres', 'mysql' or 'sqlite'.");
        }
        // The name goes into the statement as written, so it may be nothing but a plain name.
        if (preg_match('/^[A-Za-z_][A-Za-z0-9_]*\z/', $table) !== 1) {
            throw new \InvalidArgumentException(
                'table must be letters, digits and underscores, not starting with a digit.',
            );
        }

        return [
            'createTable' => "CREATE TABLE IF NOT EXISTS {$table} (cache_key VARCHAR(80) PRIMARY KEY, cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)",
            'get' => "SELECT cache_value FROM {$table} WHERE cache_key = ? AND expires_at > ?",
            'set' => "INSERT INTO {$table} (cache_key, cache_value, expires_at) VALUES (?, ?, ?) {$upsert}",
            'purge' => "DELETE FROM {$table} WHERE expires_at <= ?",
        ];
    }

    public function get(string $key): ?string
    {
        $statement = $this->run($this->sql['get'], [$key, ($this->clock)()]);
        $value = $statement->fetchColumn();
        $statement->closeCursor();

        return is_string($value) ? $value : null;
    }

    public function set(string $key, string $value, int $ttlSeconds): void
    {
        $this->run($this->sql['set'], [$key, $value, ($this->clock)() + ($this->ttlSeconds ?? $ttlSeconds)]);
    }

    /** Deletes the rows past their time. They are never read; this only saves space. */
    public function purgeExpired(): void
    {
        $this->run($this->sql['purge'], [($this->clock)()]);
    }

    /** Creates the table if it is not there. Never called for you. */
    public function createTable(): void
    {
        $this->run($this->sql['createTable'], []);
    }

    /** @param list<string|int> $values */
    private function run(string $sql, array $values): \PDOStatement
    {
        // A connection may be set to answer false where others throw: both are failures here.
        $statement = $this->pdo->prepare($sql);
        if ($statement === false) {
            throw new \RuntimeException('The database refused the cache\'s statement.');
        }
        foreach ($values as $index => $value) {
            $statement->bindValue($index + 1, $value, is_int($value) ? \PDO::PARAM_INT : \PDO::PARAM_STR);
        }
        if ($statement->execute() === false) {
            throw new \RuntimeException('The database refused the cache\'s statement.');
        }

        return $statement;
    }
}
