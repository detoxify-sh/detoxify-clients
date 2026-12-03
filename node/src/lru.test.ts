import { describe, expect, it } from "vitest";

import { DEFAULT_CACHE_MAX_AGE_MS, DEFAULT_CACHE_MAX_SIZE, LRUCache } from "./lru.js";

function clock() {
  let now = 0;

  return { now: () => now, advance: (milliseconds: number) => (now += milliseconds) };
}

describe("LRUCache", () => {
  it("returns what was stored, and nothing for a key it does not hold", () => {
    const cache = new LRUCache<string, number>();

    cache.set("a", 1);
    expect(cache.get("a")).toBe(1);
    expect(cache.get("b")).toBeUndefined();
  });

  it("defaults to 1000 entries kept six hours", () => {
    const cache = new LRUCache();

    expect(cache.maxSize).toBe(DEFAULT_CACHE_MAX_SIZE);
    expect(cache.maxSize).toBe(1000);
    expect(cache.maxAgeMs).toBe(DEFAULT_CACHE_MAX_AGE_MS);
    expect(cache.maxAgeMs).toBe(6 * 60 * 60 * 1000);
  });

  it("evicts the least recently used entry, where reading an entry uses it", () => {
    const cache = new LRUCache<string, number>({ maxSize: 2 });

    cache.set("a", 1);
    cache.set("b", 2);
    cache.get("a");
    cache.set("c", 3);
    expect(cache.get("b")).toBeUndefined();
    expect(cache.get("a")).toBe(1);
    expect(cache.get("c")).toBe(3);
    expect(cache.size).toBe(2);
  });

  it("expires an entry maxAgeMs after it was stored, however often it is read", () => {
    const time = clock();
    const cache = new LRUCache<string, number>({ maxAgeMs: 100, now: time.now });

    cache.set("a", 1);
    time.advance(60);
    expect(cache.get("a")).toBe(1);
    time.advance(39);
    expect(cache.get("a")).toBe(1);
    time.advance(1);
    expect(cache.get("a")).toBeUndefined();
    expect(cache.size).toBe(0);
  });

  it("keeps entries indefinitely with maxAgeMs null", () => {
    const time = clock();
    const cache = new LRUCache<string, number>({ maxAgeMs: null, now: time.now });

    cache.set("a", 1);
    time.advance(365 * 24 * 60 * 60 * 1000);
    expect(cache.get("a")).toBe(1);
  });

  it("replaces an entry stored again, and restarts its age", () => {
    const time = clock();
    const cache = new LRUCache<string, number>({ maxSize: 2, maxAgeMs: 100, now: time.now });

    cache.set("a", 1);
    cache.set("b", 2);
    time.advance(90);
    cache.set("a", 10);
    expect(cache.size).toBe(2);
    time.advance(90);
    expect(cache.get("a")).toBe(10);
    expect(cache.get("b")).toBeUndefined();
  });

  it("keeps nothing with maxSize 0", () => {
    const cache = new LRUCache<string, number>({ maxSize: 0 });

    cache.set("a", 1);
    expect(cache.get("a")).toBeUndefined();
  });

  it("clears", () => {
    const cache = new LRUCache<string, number>();

    cache.set("a", 1);
    cache.clear();
    expect(cache.get("a")).toBeUndefined();
  });

  it("refuses a size or an age that makes no sense", () => {
    expect(() => new LRUCache({ maxSize: -1 })).toThrow(RangeError);
    expect(() => new LRUCache({ maxSize: 1.5 })).toThrow(RangeError);
    expect(() => new LRUCache({ maxAgeMs: 0 })).toThrow(RangeError);
    expect(() => new LRUCache({ maxAgeMs: -5 })).toThrow(RangeError);
    expect(() => new LRUCache({ maxAgeMs: Number.NaN })).toThrow(RangeError);
  });
});
