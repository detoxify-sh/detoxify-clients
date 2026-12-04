import { DetoxifyError, errorFor, NetworkError, type ErrorDetail } from "./errors.js";
import { LRUCache, type CacheOptions } from "./lru.js";
import { segmentsOf } from "./segments.js";
import { VERSION } from "./version.js";

/** Probabilities from 0 to 1 that the text is each of these. */
export interface Scores {
  toxicity: number;
  severe_toxicity: number;
  obscene: number;
  threat: number;
  insult: number;
  identity_attack: number;
}

export interface AnalyzeResult {
  /** The model that produced the scores. */
  model: string;
  scores: Scores;
}

export interface DetoxifyOptions {
  /**
   * Your API key (`dtx_…`). Defaults to the `DETOXIFY_API_KEY` environment variable. With
   * neither, or with `null`, calls are anonymous and get the small anonymous allowance.
   */
  apiKey?: string | null;
  /** Defaults to https://api.detoxify.sh. */
  baseUrl?: string;
  /** How long one attempt may take, in milliseconds. Default 30000. */
  timeoutMs?: number;
  /** How many times to retry a call that may succeed if retried. Default 2. */
  maxRetries?: number;
  /**
   * Keeps recent results in memory, so analyzing the same text again neither calls the API nor
   * is charged. Default: 1000 results, each kept six hours. `false`, `null` or `maxSize: 0`
   * turns it off.
   */
  cache?: CacheOptions | false | null;
  /**
   * Sends a text longer than the API takes in one request (`MAX_TEXT_LENGTH`) as several,
   * cut between sentences where it can be. Default true. Each segment is a request of its
   * own, and is charged as one. With `false` a long text is sent whole and the API refuses
   * it (`InvalidRequestError`).
   */
  splitLongTexts?: boolean;
  /** A `fetch` to use instead of the global one. */
  fetch?: typeof fetch;
  /** How to wait before a retry. For tests; the default waits. */
  sleep?: (milliseconds: number) => Promise<void>;
}

export interface AnalyzeOptions {
  /** Cancels the call, including any wait before a retry. */
  signal?: AbortSignal;
}

export const DEFAULT_BASE_URL = "https://api.detoxify.sh";

const SCORE_FIELDS: readonly (keyof Scores)[] = [
  "toxicity",
  "severe_toxicity",
  "obscene",
  "threat",
  "insult",
  "identity_attack",
];

/** Codes that may succeed if the same call is made again. */
const RETRIED_CODES = new Set([
  "rate_limited",
  "overloaded",
  "auth_unavailable",
  "metering_unavailable",
  "analysis_failed",
  "analysis_timeout",
]);

/** The longest wait a `Retry-After` can ask for; a longer one is waited this long. */
const MAX_RETRY_AFTER_SECONDS = 60;

const sleepFor = (milliseconds: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, milliseconds));

/**
 * The Detoxify API.
 *
 * ```ts
 * const detoxify = new Detoxify(); // reads DETOXIFY_API_KEY
 * const { scores } = await detoxify.analyze("You are a wonderful person");
 * ```
 *
 * Calls that may succeed when repeated (rate limits, a busy or briefly unavailable service,
 * network failures) are retried, waiting as the API asks or backing off. A call the API
 * served but whose answer was lost on the way back is charged again when retried.
 *
 * Results are cached in memory (see `DetoxifyOptions.cache`); errors never are.
 */
export class Detoxify {
  readonly baseUrl: string;
  readonly timeoutMs: number;
  readonly maxRetries: number;
  readonly splitLongTexts: boolean;
  readonly #apiKey: string | null;
  readonly #fetch: typeof fetch;
  readonly #sleep: (milliseconds: number) => Promise<void>;
  readonly #cache: LRUCache<string, AnalyzeResult> | null;

  constructor(options: DetoxifyOptions = {}) {
    const fromEnvironment = (
      globalThis as { process?: { env?: Record<string, string | undefined> } }
    ).process?.env?.DETOXIFY_API_KEY;

    this.#apiKey = options.apiKey === undefined ? fromEnvironment || null : options.apiKey || null;
    this.baseUrl = (options.baseUrl ?? DEFAULT_BASE_URL).replace(/\/+$/, "");
    this.timeoutMs = options.timeoutMs ?? 30_000;
    this.maxRetries = options.maxRetries ?? 2;
    this.splitLongTexts = options.splitLongTexts ?? true;
    this.#fetch = options.fetch ?? globalThis.fetch.bind(globalThis);
    this.#sleep = options.sleep ?? sleepFor;
    this.#cache =
      options.cache === false || options.cache === null ? null : new LRUCache(options.cache);
  }

  /**
   * Scores one piece of text. Throws a `DetoxifyError` (or one of its subclasses).
   *
   * A text too long for one request is sent in segments (see `splitLongTexts`), and each
   * score is the highest among them: a text is as toxic as its worst part. Use
   * `analyzeSegments` for each segment's own scores.
   */
  async analyze(text: string, options: AnalyzeOptions = {}): Promise<AnalyzeResult> {
    const [first, ...others] = await this.analyzeSegments(text, options);
    const result = first!;

    for (const other of others) {
      for (const field of SCORE_FIELDS) {
        result.scores[field] = Math.max(result.scores[field], other.scores[field]);
      }
    }

    return result;
  }

  /**
   * Scores a text segment by segment: one result for each segment it was sent in, in
   * order. Always a list, of one result when the text fits in one request (or
   * `splitLongTexts` is off). Segments are sent one after another; the first error is
   * thrown and nothing more is sent.
   */
  async analyzeSegments(text: string, options: AnalyzeOptions = {}): Promise<AnalyzeResult[]> {
    if (typeof text !== "string") {
      throw new TypeError("analyze() takes the text to analyze, as a string.");
    }
    const results: AnalyzeResult[] = [];

    for (const segment of this.splitLongTexts ? segmentsOf(text) : [text]) {
      results.push(await this.#analyzeOne(segment, options));
    }

    return results;
  }

  /** One request's worth of text: from the cache, or from the API with retries. */
  async #analyzeOne(text: string, options: AnalyzeOptions): Promise<AnalyzeResult> {
    const cached = this.#cache?.get(text);

    if (cached) return copyOf(cached);
    const body = JSON.stringify({ text });

    for (let retry = 0; ; retry++) {
      const outcome = await this.#attempt(body, options.signal);

      if ("result" in outcome) {
        this.#cache?.set(text, copyOf(outcome.result));

        return outcome.result;
      }
      if (!outcome.retry || retry >= this.maxRetries) throw outcome.error;

      const retryAfter = outcome.error.retryAfter;
      const seconds =
        retryAfter === null
          ? 0.5 * 2 ** retry * (0.5 + Math.random())
          : Math.min(retryAfter, MAX_RETRY_AFTER_SECONDS);

      options.signal?.throwIfAborted();
      await this.#sleep(seconds * 1000);
      options.signal?.throwIfAborted();
    }
  }

  async #attempt(
    body: string,
    signal: AbortSignal | undefined,
  ): Promise<{ result: AnalyzeResult } | { error: DetoxifyError; retry: boolean }> {
    signal?.throwIfAborted();
    const controller = new AbortController();
    const onAbort = () => controller.abort(signal?.reason);
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, this.timeoutMs);

    signal?.addEventListener("abort", onAbort, { once: true });

    let status: number;
    let retryAfter: number | null;
    let text: string;

    try {
      const response = await this.#fetch(`${this.baseUrl}/v1/analyze`, {
        method: "POST",
        headers: this.#headers(),
        body,
        signal: controller.signal,
      });

      status = response.status;
      retryAfter = parseRetryAfter(response.headers.get("retry-after"));
      text = await response.text();
    } catch (cause) {
      // The caller's own cancellation is theirs to see, as they would from fetch.
      if (signal?.aborted) throw signal.reason;

      return {
        error: new NetworkError(
          timedOut
            ? `The API did not answer within ${this.timeoutMs} ms.`
            : "The API could not be reached.",
          { code: null, status: null, cause },
        ),
        retry: true,
      };
    } finally {
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
    }

    const json = parseJson(text);

    if (status === 200) {
      const result = readResult(json);

      return result ? { result } : { error: unexpected(status, retryAfter), retry: false };
    }

    const error = readError(json);

    if (!error) {
      return { error: unexpected(status, retryAfter), retry: status >= 502 && status <= 504 };
    }

    return {
      error: errorFor(error.message, {
        code: error.code,
        status,
        details: error.details,
        helpUrl: error.helpUrl,
        retryAfter,
      }),
      retry: RETRIED_CODES.has(error.code),
    };
  }

  #headers(): Record<string, string> {
    const runtime = (globalThis as { process?: { version?: string } }).process?.version;

    return {
      accept: "application/json",
      "content-type": "application/json",
      "user-agent": `detoxify-sh-node/${VERSION} (${runtime ? `node/${runtime}` : "javascript"})`,
      ...(this.#apiKey ? { authorization: `Bearer ${this.#apiKey}` } : {}),
    };
  }
}

function unexpected(status: number, retryAfter: number | null): DetoxifyError {
  return new DetoxifyError(`The API answered with an unexpected response (HTTP ${status}).`, {
    code: "unexpected_response",
    status,
    retryAfter,
  });
}

function parseJson(text: string): unknown {
  try {
    return JSON.parse(text) as unknown;
  } catch {
    return undefined;
  }
}

const isObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

/** Results are plain objects a caller may change, so the cache neither keeps nor hands out theirs. */
function copyOf(result: AnalyzeResult): AnalyzeResult {
  return { model: result.model, scores: { ...result.scores } };
}

function readResult(json: unknown): AnalyzeResult | null {
  if (!isObject(json) || typeof json.model !== "string" || !isObject(json.scores)) return null;
  const scores = {} as Scores;

  for (const field of SCORE_FIELDS) {
    const value = json.scores[field];

    if (typeof value !== "number") return null;
    scores[field] = value;
  }

  return { model: json.model, scores };
}

function readError(json: unknown): {
  code: string;
  message: string;
  details: ErrorDetail[] | null;
  helpUrl: string | null;
} | null {
  const error = isObject(json) ? json.error : undefined;

  if (!isObject(error) || typeof error.code !== "string" || typeof error.message !== "string") {
    return null;
  }

  return {
    code: error.code,
    message: error.message,
    details: Array.isArray(error.details)
      ? error.details.filter(isObject).map((detail) => ({
          path: String(detail.path),
          message: String(detail.message),
        }))
      : null,
    helpUrl: typeof error.help_url === "string" ? error.help_url : null,
  };
}

/** `Retry-After` in seconds, from either form it may take (seconds, or an HTTP date). */
function parseRetryAfter(value: string | null): number | null {
  if (value === null || value.trim() === "") return null;
  if (/^\d+$/.test(value.trim())) return Number(value.trim());
  const at = Date.parse(value);

  return Number.isNaN(at) ? null : Math.max(0, Math.ceil((at - Date.now()) / 1000));
}
