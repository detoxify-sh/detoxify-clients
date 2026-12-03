<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\AnalyzeResult;
use DetoxifySh\CacheOptions;
use DetoxifySh\LruCache;
use DetoxifySh\Scores;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

final class LruCacheTest extends TestCase
{
    private float $now = 0.0;

    private static function analyzed(string $model): AnalyzeResult
    {
        return new AnalyzeResult($model, new Scores(0.1, 0.1, 0.1, 0.1, 0.1, 0.1));
    }

    private function cache(int $maxSize = 1000, ?float $maxAge = 21600.0): LruCache
    {
        return new LruCache(new CacheOptions($maxSize, $maxAge, fn (): float => $this->now));
    }

    public function testReturnsWhatWasStoredAndNothingForAKeyItDoesNotHold(): void
    {
        $cache = $this->cache();
        $a = self::analyzed('a');
        $cache->set('a', $a);
        self::assertSame($a, $cache->get('a'));
        self::assertNull($cache->get('b'));
    }

    public function testDefaultsTo1000EntriesKeptSixHours(): void
    {
        $options = new CacheOptions();
        self::assertSame(1000, $options->maxSize);
        self::assertSame(6 * 60 * 60.0, $options->maxAge);
    }

    public function testEvictsTheLeastRecentlyUsedWhereReadingAnEntryUsesIt(): void
    {
        $cache = $this->cache(maxSize: 2);
        $cache->set('a', self::analyzed('a'));
        $cache->set('b', self::analyzed('b'));
        $cache->get('a');
        $cache->set('c', self::analyzed('c'));
        self::assertNull($cache->get('b'));
        self::assertSame('a', $cache->get('a')?->model);
        self::assertSame('c', $cache->get('c')?->model);
        self::assertSame(2, $cache->count());
    }

    public function testExpiresAnEntryMaxAgeAfterItWasStoredHoweverOftenItIsRead(): void
    {
        $cache = $this->cache(maxAge: 100.0);
        $cache->set('a', self::analyzed('a'));
        $this->now = 60.0;
        self::assertNotNull($cache->get('a'));
        $this->now = 99.0;
        self::assertNotNull($cache->get('a'));
        $this->now = 100.0;
        self::assertNull($cache->get('a'));
        self::assertSame(0, $cache->count());
    }

    public function testKeepsEntriesIndefinitelyWithMaxAgeNull(): void
    {
        $cache = $this->cache(maxAge: null);
        $cache->set('a', self::analyzed('a'));
        $this->now = 365 * 24 * 60 * 60.0;
        self::assertNotNull($cache->get('a'));
    }

    public function testReplacesAnEntryStoredAgainAndRestartsItsAge(): void
    {
        $cache = $this->cache(maxSize: 2, maxAge: 100.0);
        $cache->set('a', self::analyzed('a'));
        $cache->set('b', self::analyzed('b'));
        $this->now = 90.0;
        $cache->set('a', self::analyzed('a2'));
        self::assertSame(2, $cache->count());
        $this->now = 180.0;
        self::assertSame('a2', $cache->get('a')?->model);
        self::assertNull($cache->get('b'));
    }

    public function testNumericTextsAreKeysLikeAnyOther(): void
    {
        $cache = $this->cache(maxSize: 2);
        $cache->set('1', self::analyzed('one'));
        $cache->set('01', self::analyzed('zero-one'));
        $cache->set('2', self::analyzed('two'));
        self::assertNull($cache->get('1'));
        self::assertSame('zero-one', $cache->get('01')?->model);
        self::assertSame('two', $cache->get('2')?->model);
    }

    public function testKeepsNothingWithMaxSize0(): void
    {
        $cache = $this->cache(maxSize: 0);
        $cache->set('a', self::analyzed('a'));
        self::assertNull($cache->get('a'));
    }

    public function testClears(): void
    {
        $cache = $this->cache();
        $cache->set('a', self::analyzed('a'));
        $cache->clear();
        self::assertNull($cache->get('a'));
    }

    /** @return array<string, array{int, float|null}> */
    public static function senseless(): array
    {
        return [
            'negative size' => [-1, 1.0],
            'zero age' => [1, 0.0],
            'negative age' => [1, -5.0],
            'NaN age' => [1, NAN],
        ];
    }

    #[DataProvider('senseless')]
    public function testRefusesASizeOrAnAgeThatMakesNoSense(int $maxSize, ?float $maxAge): void
    {
        $this->expectException(\InvalidArgumentException::class);
        new CacheOptions($maxSize, $maxAge);
    }
}
