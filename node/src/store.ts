import type { AnalyzeResult, Scores } from "./client.js";

/**
 * Somewhere to keep results other than this process's memory: Redis, a database table,
 * anything that can keep a string under a key for a while. Give one as the `cache` option
 * and every process that shares it shares the results. `detoxify-sh/cache/redis` and
 * `detoxify-sh/cache/sql` make one from a connection you already have.
 *
 * A store never fails a call: a `get` that throws or is slow is a miss, and a `set` that
 * throws or is slow is dropped (see `cacheTimeoutMs` and `onCacheError`).
 */
export interface CacheStore {
  /** The string kept under `key`, or `null` or `undefined` when there is none. */
  get(key: string): Promise<string | null | undefined> | string | null | undefined;
  /** Keeps `value` under `key` for `ttlSeconds`. */
  set(key: string, value: string, ttlSeconds: number): unknown;
}

/** Which operation of a store failed. */
export type CacheOperation = "get" | "set";

export const CACHE_KEY_PREFIX = "detoxify:v1:";
/** The prefix of a key for a request that names a model. */
export const MODEL_CACHE_KEY_PREFIX = "detoxify:v3:";
/** The model whose answer always has every score. */
const ORIGINAL_MODEL = "original";
export const DEFAULT_CACHE_TTL_SECONDS = 6 * 60 * 60;
export const DEFAULT_CACHE_TIMEOUT_MS = 250;

export const SCORE_FIELDS: readonly (keyof Scores)[] = [
  "toxicity",
  "severe_toxicity",
  "obscene",
  "threat",
  "insult",
  "identity_attack",
  "sexual_explicit",
];

/** The six `original` always answers with; `sexual_explicit` is another model's. */
const ORIGINAL_FIELDS: ReadonlySet<keyof Scores> = new Set(SCORE_FIELDS.slice(0, 6));

export function isCacheStore(value: unknown): value is CacheStore {
  const store = value as Partial<CacheStore> | null;

  return (
    typeof store === "object" &&
    store !== null &&
    typeof store.get === "function" &&
    typeof store.set === "function"
  );
}

/**
 * The key a result is kept under: a hash of the address and the text, never the text itself,
 * so a store holds nothing a person wrote. The same in every Detoxify client, so clients in
 * different languages share one store.
 */
export async function cacheKey(baseUrl: string, text: string, model?: string): Promise<string> {
  const base = baseUrl.replace(/\/+$/, "");
  // With no model named the key is what it was before there were models to name, so
  // results kept then are still found. A named model has a prefix and a hash of its own.
  const bytes = new TextEncoder().encode(
    model === undefined ? `${base}\n${text}` : `${base}\n${model}\n${text}`,
  );
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest("SHA-256", bytes));
  let hex = "";

  for (const byte of digest) hex += byte.toString(16).padStart(2, "0");

  return (model === undefined ? CACHE_KEY_PREFIX : MODEL_CACHE_KEY_PREFIX) + hex;
}

/** A result as a store keeps it: the API's own JSON, and nothing else. */
export function encodeResult(result: AnalyzeResult): string {
  const scores: Partial<Scores> = {};

  // The scores the result has, in the API's order.
  for (const field of SCORE_FIELDS) {
    if (result.scores[field] !== undefined) scores[field] = result.scores[field];
  }

  return JSON.stringify({ model: result.model, scores });
}

/** What a store answered, as a result; `null` for anything that is not one. */
export function decodeResult(value: unknown): AnalyzeResult | null {
  if (typeof value !== "string") return null;
  let json: unknown;

  try {
    json = JSON.parse(value);
  } catch {
    return null;
  }

  return readResult(json);
}

/**
 * The API's answer to analyze, checked; `null` when it is not one. The default model must
 * have its six scores. Any other must have `toxicity`. Either has whichever of the rest
 * it sent as numbers.
 */
export function readResult(json: unknown): AnalyzeResult | null {
  if (!isObject(json) || typeof json.model !== "string" || !isObject(json.scores)) return null;
  const original = json.model === ORIGINAL_MODEL;
  const scores: Partial<Scores> = {};

  for (const field of SCORE_FIELDS) {
    const value = json.scores[field];

    if (typeof value === "number") scores[field] = value;
    else if (field === "toxicity" || (original && ORIGINAL_FIELDS.has(field))) return null;
  }

  return { model: json.model, scores: scores as Scores };
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
