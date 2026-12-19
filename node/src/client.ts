import { deviceProof, type DeviceKey } from "./device.js";
import {
  configurationError,
  DetoxifyError,
  errorFor,
  NetworkError,
  type ErrorDetail,
} from "./errors.js";
import { LRUCache, type CacheOptions } from "./lru.js";
import {
  DEFAULT_CACHE_TIMEOUT_MS,
  DEFAULT_CACHE_TTL_SECONDS,
  DEFAULT_MODEL,
  SCORE_FIELDS,
  cacheKey,
  decodeResult,
  encodeResult,
  isCacheStore,
  readResult,
  type CacheOperation,
  type CacheStore,
} from "./store.js";
import { maxTextLengthOf, segmentsOf } from "./segments.js";
import { VERSION } from "./version.js";

/**
 * Probabilities from 0 to 1 that the text is each of these. `toxicity` is always there. The
 * others are the ones the model's answer had: the default model (`original`) answers with
 * the first six, `unbiased` with all seven, and another may answer with `toxicity` alone.
 */
export interface Scores {
  toxicity: number;
  severe_toxicity?: number;
  obscene?: number;
  threat?: number;
  insult?: number;
  identity_attack?: number;
  sexual_explicit?: number;
}

export interface AnalyzeResult {
  /** The model that produced the scores. */
  model: string;
  scores: Scores;
}

/**
 * Where the client runs. `server`: on your server, with your API key. `client`: in a browser
 * or on a device, where an API key must never be, with a publishable key your server minted.
 */
export type Mode = "server" | "client";

/**
 * How a client in client mode gets a publishable key: usually a `fetch` of a route on your
 * own server that calls `createPublishableKey`. Called before the first request, and again
 * when the API says the key has expired.
 */
export type PublishableKeyProvider = () => string | Promise<string>;

/** A publishable key, as `createPublishableKey` returns it. */
export interface PublishableKey {
  /** The key's id, which its usage is listed under. Not a credential. */
  id: string;
  /** The key itself (`dtxp_…`): what you send to the browser or device. */
  key: string;
  /** When it stops working, ISO 8601. */
  expiresAt: string;
  allowedOrigins: string[] | null;
  deviceKey: string | null;
  maxUnits: number | null;
  label: string | null;
}

export interface CreatePublishableKeyOptions {
  /** Seconds until the key expires, 60 to 86400. Default 3600. */
  expiresIn?: number;
  /**
   * Origins the key may be used from, such as `https://app.example.com` or
   * `https://*.example.com`. Browsers enforce this; a program can send any origin, so also
   * keep the key short-lived or capped.
   */
  allowedOrigins?: string[];
  /** Locks the key to one device: the `thumbprint` of the device key it made. */
  deviceKey?: string;
  /** The most units the key may use in its life. */
  maxUnits?: number;
  /** Your own name for whoever the key is for, shown beside its usage. No personal data. */
  label?: string;
}

export interface DetoxifyOptions {
  /**
   * `server` or `client` (see `Mode`). Default: `client` in a browser, in React Native, and
   * wherever a publishable key or a device key is given; `server` anywhere else. In client
   * mode the client refuses an API key instead of using one where it could leak. Set it only
   * to say otherwise.
   */
  mode?: Mode;
  /**
   * Server mode. Your API key (`dtx_…`). Defaults to the `DETOXIFY_API_KEY` environment
   * variable. With neither, or with `null`, calls are anonymous and get the small anonymous
   * allowance.
   */
  apiKey?: string | null;
  /**
   * Client mode. A publishable key (`dtxp_…`) from your server, or a function that fetches
   * one; with a function the client replaces an expired key by itself. With neither, calls
   * are anonymous.
   */
  publishableKey?: string | PublishableKeyProvider | null;
  /**
   * Client mode. The device key the publishable key is locked to (`createDeviceKey`); each
   * request is then signed with it.
   */
  deviceKey?: DeviceKey | null;
  /**
   * The model to score with, for every call that does not name one itself: `textdetox`, say,
   * which reads many languages, returns only `toxicity`, needs a paid plan and costs more
   * units. Default: none, which is the API's default model (`original`).
   */
  model?: string;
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
   *
   * Or a store (`CacheStore`), to keep results somewhere processes can share, such as Redis
   * or a database table, in place of memory: see `detoxify-sh/cache/redis` and
   * `detoxify-sh/cache/sql`. A store that fails or is slow never fails a call.
   */
  cache?: CacheOptions | CacheStore | false | null;
  /**
   * How long one read or write of a cache store may take, in milliseconds. Default 250. Past
   * it a read is a miss and a write is dropped. Memory needs no limit and has none.
   */
  cacheTimeoutMs?: number;
  /** Told when a cache store fails or is too slow. Nothing is logged otherwise. */
  onCacheError?: (error: unknown, operation: CacheOperation) => void;
  /**
   * Sends a text longer than the model takes in one request (`MAX_TEXT_LENGTHS`) as several,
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
  /** The model to score this text with, in place of the client's (`DetoxifyOptions.model`). */
  model?: string;
  /** Cancels the call, including any wait before a retry. */
  signal?: AbortSignal;
}

/** How `submit` and `submitLarge` are told where a result goes. */
export interface SubmitOptions extends AnalyzeOptions {
  /**
   * One of your account's environments (`production`, say): the webhooks you gave that
   * environment in the console are the ones sent the result.
   */
  environment: string;
}

/** What `submit` answers with: where the result will be. */
export interface Submission {
  /** The result's id: what `getResult` takes, and what a webhook's delivery names. */
  id: string;
  /** Always `pending`: the text has been taken, not scored. */
  status: string;
  environment: string;
}

/**
 * The result of an asynchronous call, as `getResult` finds it: not scored yet, scored, or
 * failed. Tell them apart by `status`.
 */
export type AsyncResult =
  | { id: string; status: "pending" }
  | {
      id: string;
      status: "completed";
      /** What `analyze` would have answered. */
      result: AnalyzeResult;
    }
  | {
      id: string;
      status: "failed";
      /** Why it could not be scored: one of the API's error codes, and its meaning. */
      error: { code: string; message: string };
    };

export interface WaitOptions {
  /** How long the waits between asks may add up to, in milliseconds. Default 60000. */
  timeoutMs?: number;
  /** Cancels the wait. */
  signal?: AbortSignal;
}

export const DEFAULT_BASE_URL = "https://api.detoxify.sh";
/** How long `waitForResult` waits for a result unless told otherwise. */
export const DEFAULT_WAIT_TIMEOUT_MS = 60_000;

/** The waits between `waitForResult`'s asks: half a second, doubling, never over five. */
const FIRST_WAIT_SECONDS = 0.5;
const LONGEST_WAIT_SECONDS = 5;

const API_KEY_PREFIX = "dtx_";
const PUBLISHABLE_KEY_PREFIX = "dtxp_";

/** Whether this is a web page. */
const inBrowser = () =>
  typeof (globalThis as { window?: unknown }).window !== "undefined" &&
  typeof (globalThis as { document?: unknown }).document !== "undefined";

/**
 * Whether this is a web page or a React Native app: where the code is on someone else's
 * device, so client mode is chosen without being asked for.
 */
const onDevice = () =>
  inBrowser() ||
  (globalThis as { navigator?: { product?: unknown } }).navigator?.product === "ReactNative";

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
 *
 * In a browser or an app, never use your API key. Your server mints a short-lived
 * publishable key (`createPublishableKey`), and the page uses that:
 *
 * ```ts
 * const detoxify = new Detoxify({
 *   mode: "client",
 *   publishableKey: () => fetch("/detoxify-key").then((response) => response.text()),
 * });
 * ```
 */
export class Detoxify {
  readonly mode: Mode;
  /** The model calls are scored with unless they name one; undefined for the API's default. */
  readonly model: string | undefined;
  readonly baseUrl: string;
  readonly timeoutMs: number;
  readonly maxRetries: number;
  readonly splitLongTexts: boolean;
  readonly #apiKey: string | null;
  /** Client mode: the key in use, and how to get another. */
  #publishableKey: string | null;
  readonly #provider: PublishableKeyProvider | null;
  #fetchingKey: Promise<string> | null = null;
  readonly #deviceKey: DeviceKey | null;
  readonly #fetch: typeof fetch;
  readonly #sleep: (milliseconds: number) => Promise<void>;
  readonly #cache: LRUCache<string, AnalyzeResult> | null;
  readonly #store: CacheStore | null;
  readonly #cacheTimeoutMs: number;
  readonly #onCacheError: ((error: unknown, operation: CacheOperation) => void) | null;

  constructor(options: DetoxifyOptions = {}) {
    // Not asked for, it is client mode where nothing else makes sense: with a publishable or
    // device key, which only client mode takes, and on someone else's device.
    this.mode =
      options.mode ??
      (options.publishableKey || options.deviceKey || onDevice() ? "client" : "server");

    if (this.mode !== "server" && this.mode !== "client") {
      throw configurationError('mode must be "server" or "client".');
    }

    if (this.mode === "client") {
      // The environment is not read at all: a bundler may have inlined a server's variable.
      if (options.apiKey) {
        throw configurationError(
          "An API key must not be used in client mode: anyone using the page or app could read it. " +
            "Mint a publishable key on your server (createPublishableKey) and pass it as publishableKey.",
        );
      }

      const given = options.publishableKey ?? null;

      this.#apiKey = null;
      this.#provider = typeof given === "function" ? given : null;
      this.#publishableKey = typeof given === "string" ? checkedPublishableKey(given) : null;
      this.#deviceKey = options.deviceKey ?? null;
    } else {
      const fromEnvironment = (
        globalThis as { process?: { env?: Record<string, string | undefined> } }
      ).process?.env?.DETOXIFY_API_KEY;

      this.#apiKey =
        options.apiKey === undefined ? fromEnvironment || null : options.apiKey || null;

      if (this.#apiKey?.startsWith(PUBLISHABLE_KEY_PREFIX)) {
        throw configurationError(
          'A publishable key is for client mode: pass it as publishableKey with mode: "client".',
        );
      }

      if (options.publishableKey || options.deviceKey) {
        throw configurationError(
          'publishableKey and deviceKey are for client mode: set mode: "client".',
        );
      }

      this.#provider = null;
      this.#publishableKey = null;
      this.#deviceKey = null;
    }

    this.model = checkedModel(options.model);
    this.baseUrl = (options.baseUrl ?? DEFAULT_BASE_URL).replace(/\/+$/, "");
    this.timeoutMs = options.timeoutMs ?? 30_000;
    this.maxRetries = options.maxRetries ?? 2;
    this.splitLongTexts = options.splitLongTexts ?? true;
    this.#fetch = options.fetch ?? globalThis.fetch.bind(globalThis);
    this.#sleep = options.sleep ?? sleepFor;
    this.#store = isCacheStore(options.cache) ? options.cache : null;
    this.#cache =
      this.#store || options.cache === false || options.cache === null
        ? null
        : new LRUCache(options.cache as CacheOptions | undefined);
    this.#cacheTimeoutMs = options.cacheTimeoutMs ?? DEFAULT_CACHE_TIMEOUT_MS;
    if (!(this.#cacheTimeoutMs > 0)) throw new RangeError("cacheTimeoutMs must be more than 0.");
    this.#onCacheError = options.onCacheError ?? null;
  }

  /**
   * Server mode. Mints a publishable key for a browser or device to call the API with, so
   * your API key never leaves your server. Send `key` to the client. Its calls count
   * against your account exactly as your own do. Minting is free.
   */
  async createPublishableKey(
    options: CreatePublishableKeyOptions = {},
    callOptions: AnalyzeOptions = {},
  ): Promise<PublishableKey> {
    if (this.mode !== "server") {
      throw configurationError(
        "A client in client mode cannot mint publishable keys: do it on your server.",
      );
    }

    if (!this.#apiKey) {
      throw configurationError("Minting a publishable key needs your API key.");
    }

    const body: Record<string, unknown> = {};

    if (options.expiresIn !== undefined) body.expires_in = options.expiresIn;
    if (options.allowedOrigins !== undefined) body.allowed_origins = options.allowedOrigins;
    if (options.deviceKey !== undefined) body.device_key = options.deviceKey;
    if (options.maxUnits !== undefined) body.max_units = options.maxUnits;
    if (options.label !== undefined) body.label = options.label;

    return this.#call(
      { body: JSON.stringify(body), method: "POST", ok: 200, path: "/v1/publishable-keys" },
      readPublishableKey,
      callOptions,
    );
  }

  /**
   * Server mode. Hands a text over to be scored later, and returns at once with the id its
   * result will have. When it is scored, the webhooks of `environment` are each sent the
   * result (check a delivery with `verifyWebhook`); `getResult` and `waitForResult` fetch
   * it by the id. Needs a paid plan. Costs what `analyze` costs, once it is scored.
   *
   * The text is sent whole: one longer than the model takes is refused by the API
   * (`InvalidRequestError`). Use `submitLarge` for those. Nothing is read from or kept in
   * the cache.
   */
  async submit(text: string, options: SubmitOptions): Promise<Submission> {
    const { environment, model } = this.#submitting(text, options);

    return this.#submitOne(text, environment, model, options);
  }

  /**
   * `submit` for a text of any length: a text longer than the model takes is sent in
   * segments, cut as `analyze` cuts it, and each segment is a submission of its own, with
   * its own id and its own delivery. One submission per segment, in order; always a list.
   *
   * Segments are sent one after another. The first error is thrown and nothing more is
   * sent, but the segments already taken stay taken: they are scored, charged and
   * delivered.
   */
  async submitLarge(text: string, options: SubmitOptions): Promise<Submission[]> {
    const { environment, model } = this.#submitting(text, options);
    const submissions: Submission[] = [];

    for (const segment of segmentsOf(text, maxTextLengthOf(model))) {
      submissions.push(await this.#submitOne(segment, environment, model, options));
    }

    return submissions;
  }

  /**
   * Server mode. The result of an asynchronous call, by the id `submit` answered with:
   * `pending`, `completed` with the scores, or `failed` with why. A failed result is
   * returned, not thrown. An id that is not yours, or is no longer kept (three days after
   * your last call for it), throws a `DetoxifyError` of code `not_found`. Free.
   */
  async getResult(id: string, options: AnalyzeOptions = {}): Promise<AsyncResult> {
    this.#serverOnly("fetch a result");

    if (typeof id !== "string" || id === "") {
      throw new TypeError("getResult() takes the result's id, as a string.");
    }

    return this.#call(
      { method: "GET", ok: 200, path: `/v1/results/${pathSegment(id)}` },
      readAsyncResult,
      options,
    );
  }

  /**
   * Server mode. Asks for a result until it is no longer pending, and returns it:
   * `completed` or `failed`. It asks at once, then after half a second, then after twice
   * as long each time up to five seconds. If the waits would add up to more than
   * `timeoutMs`, it throws a `DetoxifyError` of code `wait_timeout`: the result may still
   * come, so ask again later or rely on your webhook.
   */
  async waitForResult(
    id: string,
    options: WaitOptions = {},
  ): Promise<Exclude<AsyncResult, { status: "pending" }>> {
    const limit = (options.timeoutMs ?? DEFAULT_WAIT_TIMEOUT_MS) / 1000;
    let waited = 0;

    for (let wait = FIRST_WAIT_SECONDS; ; wait = Math.min(wait * 2, LONGEST_WAIT_SECONDS)) {
      const result = await this.getResult(id, options);

      if (result.status !== "pending") return result;

      if (waited + wait > limit) {
        throw new DetoxifyError(
          `The result was still pending after ${waited} seconds of waiting.`,
          { code: "wait_timeout", status: null },
        );
      }

      options.signal?.throwIfAborted();
      await this.#sleep(wait * 1000);
      options.signal?.throwIfAborted();
      waited += wait;
    }
  }

  /** What `submit` and `submitLarge` check before sending anything. */
  #submitting(
    text: string,
    options: SubmitOptions,
  ): { environment: string; model: string | undefined } {
    this.#serverOnly("make an asynchronous call");

    if (typeof text !== "string") {
      throw new TypeError("submit() takes the text to analyze, as a string.");
    }

    const environment = (options as SubmitOptions | undefined)?.environment;

    if (typeof environment !== "string" || environment === "") {
      throw new TypeError(
        'submit() takes the environment whose webhooks get the result: { environment: "production" }.',
      );
    }

    return { environment, model: checkedModel(options.model) ?? this.model };
  }

  #submitOne(
    text: string,
    environment: string,
    model: string | undefined,
    options: AnalyzeOptions,
  ): Promise<Submission> {
    return this.#call(
      {
        body: JSON.stringify(
          model === undefined ? { text, environment } : { text, model, environment },
        ),
        method: "POST",
        // Taken, to be answered later. Scores at once (a 200) are not what was asked for.
        ok: 202,
        path: "/v1/analyze",
      },
      readSubmission,
      options,
    );
  }

  /**
   * Asynchronous calls and their results are a server's: the API refuses a publishable
   * key for them, so a client in client mode says so before sending anything.
   */
  #serverOnly(what: string): void {
    if (this.mode !== "server") {
      throw configurationError(
        `A client in client mode cannot ${what}: do it on your server, with your API key.`,
      );
    }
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
        const [highest, score] = [result.scores[field], other.scores[field]];

        // Only the scores the model has: one it does not return stays absent.
        if (highest !== undefined && score !== undefined && score > highest) {
          result.scores[field] = score;
        }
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
    const model = checkedModel(options.model) ?? this.model;
    const limit = maxTextLengthOf(model);
    const results: AnalyzeResult[] = [];

    for (const segment of this.splitLongTexts ? segmentsOf(text, limit) : [text]) {
      results.push(await this.#analyzeOne(segment, model, options));
    }

    return results;
  }

  /** One request's worth of text: from the cache, or from the API with retries. */
  async #analyzeOne(
    text: string,
    model: string | undefined,
    options: AnalyzeOptions,
  ): Promise<AnalyzeResult> {
    const store = this.#store;
    const key = store ? await cacheKey(this.baseUrl, text, model) : memoryKey(text, model);
    const cached = store
      ? decodeResult(await this.#storeCall("get", () => store.get(key)))
      : this.#cache?.get(key);

    if (cached) return copyOf(cached);

    const result = await this.#call(
      {
        // No model named is no `model` sent: the request it always was.
        body: JSON.stringify(model === undefined ? { text } : { text, model }),
        method: "POST",
        ok: 200,
        path: "/v1/analyze",
      },
      readResult,
      options,
    );

    if (store) {
      // Waited for, up to the limit, so the result is kept by the time the caller has it.
      await this.#storeCall("set", () =>
        store.set(key, encodeResult(result), DEFAULT_CACHE_TTL_SECONDS),
      );
    } else {
      this.#cache?.set(key, copyOf(result));
    }

    return result;
  }

  /**
   * One read or write of the store, which may throw, reject or never answer. None of those
   * may fail the call it is part of: each is reported and answers nothing.
   */
  async #storeCall<T>(operation: CacheOperation, call: () => T | Promise<T>): Promise<T | null> {
    let timer: ReturnType<typeof setTimeout> | undefined;

    try {
      return await Promise.race([
        Promise.resolve().then(call),
        new Promise<never>((_, reject) => {
          timer = setTimeout(
            () => reject(new Error(`The cache store's ${operation} took too long.`)),
            this.#cacheTimeoutMs,
          );
        }),
      ]);
    } catch (error) {
      try {
        this.#onCacheError?.(error, operation);
      } catch {
        // A hook that throws must not fail the call either.
      }

      return null;
    } finally {
      clearTimeout(timer);
    }
  }

  /** One call to the API: its attempts, the waits between them, and one change of key. */
  async #call<T>(
    request: ApiRequest,
    read: (json: unknown) => T | null,
    options: AnalyzeOptions,
  ): Promise<T> {
    let refreshed = false;

    for (let retry = 0; ;) {
      const credential = await this.#credential();
      const outcome = await this.#attempt(request, read, credential, options.signal);

      if ("result" in outcome) return outcome.result;

      // An expired publishable key is not a failure to wait out: get another and send the
      // request again at once. Once for each call, so a server handing out dead keys ends
      // in its error, not in a loop.
      if (
        outcome.error.code === "publishable_key_expired" &&
        this.#provider &&
        credential &&
        !refreshed
      ) {
        refreshed = true;
        await this.#replaceKey(credential);
        continue;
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
      retry++;
    }
  }

  /** The key to send: the API key, or the publishable key, fetched if there is none yet. */
  async #credential(): Promise<string | null> {
    if (this.mode === "server") return this.#apiKey;
    if (this.#publishableKey || !this.#provider) return this.#publishableKey;

    return this.#fetchKey();
  }

  /** Fetches a key to replace `stale`, unless a call in flight beside this one already has. */
  async #replaceKey(stale: string): Promise<void> {
    if (this.#publishableKey === stale) this.#publishableKey = null;
    if (!this.#publishableKey) await this.#fetchKey();
  }

  /** Asks the provider for a key. Calls in flight together share one fetch. */
  #fetchKey(): Promise<string> {
    if (this.#fetchingKey) return this.#fetchingKey;

    // Started a tick later, so a provider that throws at once rejects this promise like one
    // that fails later, and the promise is in place before anything can clear it.
    const fetching = Promise.resolve()
      .then(() => this.#provider!())
      .then((key) => (this.#publishableKey = checkedPublishableKey(key)));
    const done = () => {
      if (this.#fetchingKey === fetching) this.#fetchingKey = null;
    };

    this.#fetchingKey = fetching;
    // A failed fetch is not kept: the next call asks again.
    fetching.then(done, done);

    return fetching;
  }

  async #attempt<T>(
    request: ApiRequest,
    read: (json: unknown) => T | null,
    credential: string | null,
    signal: AbortSignal | undefined,
  ): Promise<{ result: T } | { error: DetoxifyError; retry: boolean }> {
    signal?.throwIfAborted();
    const url = `${this.baseUrl}${request.path}`;
    // Signed before the timer starts: it is ours to do, not the API's to answer.
    const headers = await this.#headers(url, credential, request);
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
      const response = await this.#fetch(url, {
        method: request.method,
        headers,
        ...(request.body === undefined ? {} : { body: request.body }),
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

    // The one status that is this call's answer. Any other 2xx is not: scores in answer to
    // `submit`, or a 202 in answer to `analyze`, falls through to "unexpected" below.
    if (status === request.ok) {
      const result = read(json);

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

  async #headers(
    url: string,
    credential: string | null,
    request: ApiRequest,
  ): Promise<Record<string, string>> {
    const runtime = (globalThis as { process?: { version?: string } }).process?.version;

    return {
      accept: "application/json",
      ...(request.body === undefined ? {} : { "content-type": "application/json" }),
      // Not from a web page: a browser sends its own, and asking to set it would add a
      // header the API's cross-origin rules have no need to allow.
      ...(inBrowser()
        ? {}
        : {
            "user-agent": `detoxify-sh-node/${VERSION} (${runtime ? `node/${runtime}` : "javascript"})`,
          }),
      ...(credential ? { authorization: `Bearer ${credential}` } : {}),
      ...(credential && this.#deviceKey
        ? {
            dpop: await deviceProof(this.#deviceKey, {
              method: request.method,
              publishableKey: credential,
              url,
            }),
          }
        : {}),
    };
  }
}

/** One request to the API: what is sent, and the status that is its answer. */
interface ApiRequest {
  method: "GET" | "POST";
  path: string;
  body?: string;
  ok: 200 | 202;
}

/**
 * An id as one segment of a path, whatever it holds: every byte but letters, digits and
 * `-._~` percent-encoded, so no id can name another path.
 */
const pathSegment = (id: string) =>
  encodeURIComponent(id).replace(
    /[!'()*]/g,
    (character) => `%${character.charCodeAt(0).toString(16).toUpperCase()}`,
  );

function readSubmission(json: unknown): Submission | null {
  if (
    !isObject(json) ||
    typeof json.id !== "string" ||
    typeof json.status !== "string" ||
    typeof json.environment !== "string"
  ) {
    return null;
  }

  return { environment: json.environment, id: json.id, status: json.status };
}

function readAsyncResult(json: unknown): AsyncResult | null {
  if (!isObject(json) || typeof json.id !== "string") return null;

  if (json.status === "pending") return { id: json.id, status: "pending" };

  if (json.status === "completed") {
    const result = readResult(json.result);

    return result ? { id: json.id, result, status: "completed" } : null;
  }

  const error = json.error;

  return json.status === "failed" &&
    isObject(error) &&
    typeof error.code === "string" &&
    typeof error.message === "string"
    ? { error: { code: error.code, message: error.message }, id: json.id, status: "failed" }
    : null;
}

/** A model's name as given, or undefined for none; anything else is a mistake in the setup. */
function checkedModel(model: unknown): string | undefined {
  if (model === undefined || model === null) return undefined;
  if (typeof model !== "string" || model === "") {
    throw configurationError('model must be the name of a model, such as "textdetox".');
  }

  return model;
}

/**
 * The memory cache's key: one model's result for a text is never another's. No model named
 * is the default model, as it is to the API. The model's length comes first so that no text
 * can be mistaken for a model and a text.
 */
const memoryKey = (text: string, model: string = DEFAULT_MODEL) =>
  `${model.length}:${model}${text}`;

/** A publishable key as given or fetched, or the reason it cannot be one. */
function checkedPublishableKey(key: unknown): string {
  if (typeof key !== "string" || key === "") {
    throw configurationError("The publishable key must be a string (dtxp_…).");
  }

  if (key.startsWith(API_KEY_PREFIX)) {
    throw configurationError(
      "That is an API key, not a publishable key. An API key must never reach a browser or device: " +
        "have your server mint a publishable key (createPublishableKey) and send that.",
    );
  }

  return key;
}

function readPublishableKey(json: unknown): PublishableKey | null {
  if (
    !isObject(json) ||
    typeof json.id !== "string" ||
    typeof json.publishable_key !== "string" ||
    typeof json.expires_at !== "string"
  ) {
    return null;
  }

  return {
    id: json.id,
    key: json.publishable_key,
    expiresAt: json.expires_at,
    allowedOrigins: Array.isArray(json.allowed_origins)
      ? json.allowed_origins.filter((origin): origin is string => typeof origin === "string")
      : null,
    deviceKey: typeof json.device_key === "string" ? json.device_key : null,
    maxUnits: typeof json.max_units === "number" ? json.max_units : null,
    label: typeof json.label === "string" ? json.label : null,
  };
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
