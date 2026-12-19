import type { AnalyzeResult } from "./client.js";
import { DetoxifyError } from "./errors.js";
import { DEFAULT_MODEL, readResult } from "./store.js";

/*
 * What an asynchronous call needs that is not a request: the id a text's result has, and
 * checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so
 * both are plain functions, and work wherever there is Web Crypto: Node.js, Deno, Bun,
 * a Worker or a browser.
 */

/** What a delivery says happened: a result is ready, or the call could not be scored. */
export interface WebhookEvent {
  /** This delivery's id, the same on every retry: drop one you have already handled. */
  id: string;
  /** `analysis.completed` or `analysis.failed`; or a type newer than this client, as sent. */
  type: string;
  /** When the result was ready, ISO 8601. */
  created: string;
  /** The environment the call named. */
  environment: string;
  /** The id the call was answered with (`Submission.id`). */
  resultId: string;
  /** The scores, on `analysis.completed`: what `analyze` would have answered. */
  result?: AnalyzeResult;
  /** Why, on `analysis.failed`. */
  error?: { code: string; message: string };
}

export interface VerifyWebhookOptions {
  /** How far the delivery's timestamp may be from now, in seconds. Default 300. */
  toleranceSeconds?: number;
  /** The present time, in seconds since 1970. For tests; the default is the clock. */
  now?: number;
}

/** The headers of a request, however the framework at hand holds them. */
export type WebhookHeaders =
  | { get(name: string): string | null | undefined }
  | Record<string, string | readonly string[] | undefined | null>;

/** How far a delivery's timestamp may be from now unless told otherwise, in seconds. */
export const DEFAULT_WEBHOOK_TOLERANCE_SECONDS = 300;

/**
 * The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
 * here and not left to `\s`, so that it is the same list every client carries.
 */
const WHITESPACE: ReadonlySet<number> = new Set([
  0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005,
  0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff,
]);

const encoder = new TextEncoder();

function subtle(): SubtleCrypto {
  const found = (globalThis as { crypto?: { subtle?: SubtleCrypto } }).crypto?.subtle;

  if (!found) {
    throw new DetoxifyError(
      "This needs Web Crypto (crypto.subtle), which this runtime does not have.",
      { code: "invalid_configuration", status: null },
    );
  }

  return found;
}

const hex = (bytes: ArrayBuffer): string =>
  [...new Uint8Array(bytes)].map((byte) => byte.toString(16).padStart(2, "0")).join("");

/**
 * A text as the API cleans it before it measures, scores or names it: no whitespace at
 * either end, and each run of whitespace inside as one space.
 */
function cleaned(text: string): string {
  let out = "";
  let pending = false;

  // Every whitespace code point is in the basic plane, so code units will do.
  for (let i = 0; i < text.length; i += 1) {
    if (WHITESPACE.has(text.charCodeAt(i))) {
      pending = out !== "";
    } else {
      out += pending ? ` ${text[i]}` : text[i];
      pending = false;
    }
  }

  return out;
}

/**
 * The id the result of scoring `text` with `model` has: what `submit` answers with for
 * them, computed here without a request. With it you can tell which text a webhook's
 * delivery is about without keeping the ids you were given.
 *
 * It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
 * cleans it. No model named is the default model (`original`).
 */
export async function resultId(text: string, model?: string): Promise<string> {
  if (typeof text !== "string") {
    throw new TypeError("resultId() takes the text, as a string.");
  }

  return hex(
    await subtle().digest("SHA-256", encoder.encode(`${model ?? DEFAULT_MODEL}\0${cleaned(text)}`)),
  );
}

const invalid = (message: string) =>
  new DetoxifyError(`This is not a genuine webhook delivery: ${message}.`, {
    code: "invalid_webhook",
    status: null,
  });

function header(headers: WebhookHeaders, name: string): string | undefined {
  if (typeof (headers as { get?: unknown }).get === "function") {
    return (headers as { get(name: string): string | null | undefined }).get(name) ?? undefined;
  }

  for (const [given, value] of Object.entries(headers)) {
    if (given.toLowerCase() !== name) continue;

    const one = Array.isArray(value) ? value[0] : value;

    if (typeof one === "string") return one;
  }

  return undefined;
}

/**
 * Checks that a request to your webhook came from us, and returns what it says.
 *
 * `secret` is the webhook's secret (`whsec_…`), as the console showed it. `headers` are the
 * request's. `body` is the request's body exactly as it arrived, before any JSON parsing: a
 * body parsed and written out again is not the body that was signed.
 *
 * Throws a `DetoxifyError` of code `invalid_webhook` if the signature is not ours, the
 * delivery is older than the tolerance (someone sending an old one again), or the body is
 * not an event. Answer those with a 400, and anything this returns with a 2xx.
 */
export async function verifyWebhook(
  secret: string,
  headers: WebhookHeaders,
  body: string | Uint8Array,
  options: VerifyWebhookOptions = {},
): Promise<WebhookEvent> {
  if (typeof secret !== "string" || secret === "") {
    throw new DetoxifyError("verifyWebhook() needs the webhook's secret (whsec_…).", {
      code: "invalid_configuration",
      status: null,
    });
  }

  const id = header(headers, "webhook-id");
  const timestamp = header(headers, "webhook-timestamp");
  const signature = header(headers, "webhook-signature");

  if (id === undefined || timestamp === undefined || signature === undefined) {
    throw invalid("a webhook-id, webhook-timestamp or webhook-signature header is missing");
  }

  if (!/^[0-9]+$/.test(timestamp)) {
    throw invalid("its timestamp is not a whole number");
  }

  const now = options.now ?? Math.floor(Date.now() / 1000);
  const tolerance = options.toleranceSeconds ?? DEFAULT_WEBHOOK_TOLERANCE_SECONDS;

  if (Math.abs(now - Number(timestamp)) > tolerance) {
    throw invalid("its timestamp is too far from now");
  }

  const bytes = typeof body === "string" ? encoder.encode(body) : body;
  const prefix = encoder.encode(`${id}.${timestamp}.`);
  const signed = new Uint8Array(prefix.length + bytes.length);

  signed.set(prefix);
  signed.set(bytes, prefix.length);

  const key = await subtle().importKey(
    "raw",
    encoder.encode(secret),
    { hash: "SHA-256", name: "HMAC" },
    false,
    ["sign"],
  );
  const expected = `v1=${hex(await subtle().sign("HMAC", key, signed))}`;
  let genuine = false;
  let versioned = false;

  // Every entry is compared, and each in full whatever differs, so the time taken says
  // nothing of which entry matched or where one differed.
  for (const entry of signature.split(" ")) {
    if (!entry.startsWith("v1=")) continue;

    versioned = true;

    let difference = entry.length ^ expected.length;

    for (let i = 0; i < expected.length; i += 1) {
      difference |= expected.charCodeAt(i) ^ (entry.charCodeAt(i) || 0);
    }

    if (difference === 0) genuine = true;
  }

  if (!versioned) throw invalid("its signature header has no v1 signature");
  if (!genuine) throw invalid("its signature does not match");

  const event = readEvent(
    parseJson(typeof body === "string" ? body : new TextDecoder().decode(body)),
  );

  if (!event) throw invalid("its body is not an event");

  return event;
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

function readEvent(json: unknown): WebhookEvent | null {
  if (
    !isObject(json) ||
    typeof json.id !== "string" ||
    typeof json.type !== "string" ||
    typeof json.created !== "string" ||
    typeof json.environment !== "string" ||
    typeof json.result_id !== "string"
  ) {
    return null;
  }

  const result = readResult(json.result);
  const error = json.error;

  return {
    id: json.id,
    type: json.type,
    created: json.created,
    environment: json.environment,
    resultId: json.result_id,
    ...(result ? { result } : {}),
    ...(isObject(error) && typeof error.code === "string" && typeof error.message === "string"
      ? { error: { code: error.code, message: error.message } }
      : {}),
  };
}
