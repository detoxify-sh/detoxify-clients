import { createServer } from "node:net";

import { afterAll, beforeAll, describe, expect, it } from "vitest";

// @ts-expect-error: a plain .mjs module shared by every client's runner.
import { CASES, startConformanceServer } from "../../conformance/server.mjs";
import * as detoxify from "./index.js";

/*
 * Plays every case in conformance/cases.json against this client. The rules for a
 * runner are at the top of that file.
 */
interface Expected {
  class: string;
  code: string | null;
  status: number | null;
  message?: string;
  helpUrl: string | null;
  details: unknown;
  retryAfter: number | null;
}

interface Case {
  name: string;
  connect?: "refused";
  env?: Record<string, string>;
  requires?: string[];
  client: {
    apiKey?: string;
    maxRetries?: number;
    timeoutMs?: number;
    splitLongTexts?: boolean;
    mode?: "client" | "server";
    publishableKey?: string;
    publishableKeys?: string[];
    deviceKey?: boolean;
    model?: string;
  };
  call?: { model?: string };
  method?:
    | "analyze"
    | "analyzeSegments"
    | "createPublishableKey"
    | "submit"
    | "submitLarge"
    | "getResult"
    | "waitForResult";
  /** For submit and submitLarge. */
  environment?: string;
  /** For getResult and waitForResult. */
  id?: string;
  waitTimeoutMs?: number;
  params?: detoxify.CreatePublishableKeyOptions;
  text?: string;
  repeat?: { unit: string; times: number }[];
  expect: {
    result?: unknown;
    results?: unknown[];
    publishableKey?: unknown;
    submission?: unknown;
    submissions?: unknown[];
    asyncResult?: unknown;
    keyFetches?: number;
    authorizations?: string[];
    deviceProofs?: number;
    segments?: number[];
    models?: (string | null)[];
    error?: Expected;
    attempts: number | null;
    delays?: (number | "backoff")[];
    request?: {
      authorization?: string | null;
      body?: unknown;
      method?: string;
      path?: string;
    };
  };
}

interface Recorded {
  method: string;
  path: string;
  headers: Record<string, string | undefined>;
  body: string;
  deviceProof?: { valid: boolean; problem: string | null; thumbprint: string; jti: string };
}

const { apiKey, userAgent, maxTextLength, maxTextLengths, cases } = CASES as {
  apiKey: string;
  userAgent: string;
  maxTextLength: number;
  maxTextLengths: Record<string, number>;
  cases: Case[];
};

/** A case's text: its `text`, then each of its `repeat` runs. */
const textOf = (entry: Case) =>
  (entry.text ?? "") + (entry.repeat ?? []).map((run) => run.unit.repeat(run.times)).join("");

async function closedPort(): Promise<number> {
  const server = createServer();

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as { port: number };

  await new Promise((resolve) => server.close(resolve));

  return port;
}

describe("conformance", () => {
  let server: { url: string; close: () => Promise<void> };
  const savedKey = process.env.DETOXIFY_API_KEY;

  beforeAll(async () => {
    server = await startConformanceServer();
  });
  afterAll(async () => {
    await server.close();
    if (savedKey === undefined) delete process.env.DETOXIFY_API_KEY;
    else process.env.DETOXIFY_API_KEY = savedKey;
  });

  it("carries the API's longest text", () => {
    expect(detoxify.MAX_TEXT_LENGTH).toBe(maxTextLength);
    expect(detoxify.MAX_TEXT_LENGTHS).toEqual(maxTextLengths);
  });

  it.each(cases.map((entry) => [entry.name, entry] as const))("%s", async (_, entry) => {
    await fetch(`${server.url}/_requests/${entry.name}`, { method: "DELETE" });
    if (entry.env?.DETOXIFY_API_KEY) process.env.DETOXIFY_API_KEY = entry.env.DETOXIFY_API_KEY;
    else delete process.env.DETOXIFY_API_KEY;

    const delays: number[] = [];
    const keys = entry.client.publishableKeys;
    let keyFetches = 0;
    const deviceKey = entry.client.deviceKey ? await detoxify.createDeviceKey() : undefined;
    const text = textOf(entry);
    // Making the client is part of the case: a setup the client refuses is its outcome.
    const outcome = await (async () => {
      const client = new detoxify.Detoxify({
        mode: entry.client.mode,
        apiKey: entry.client.apiKey,
        publishableKey: keys
          ? async () => keys[Math.min(keyFetches++, keys.length - 1)]!
          : entry.client.publishableKey,
        deviceKey,
        model: entry.client.model,
        baseUrl:
          entry.connect === "refused"
            ? `http://127.0.0.1:${await closedPort()}`
            : `${server.url}/case/${entry.name}`,
        maxRetries: entry.client.maxRetries,
        timeoutMs: entry.client.timeoutMs,
        splitLongTexts: entry.client.splitLongTexts,
        sleep: async (milliseconds) => {
          delays.push(milliseconds / 1000);
        },
      });

      switch (entry.method) {
        case "createPublishableKey":
          return client.createPublishableKey(entry.params);
        case "analyzeSegments":
          return client.analyzeSegments(text, entry.call);
        case "submit":
          return client.submit(text, { ...entry.call, environment: entry.environment! });
        case "submitLarge":
          return client.submitLarge(text, { ...entry.call, environment: entry.environment! });
        case "getResult":
          return client.getResult(entry.id!);
        case "waitForResult":
          return client.waitForResult(entry.id!, { timeoutMs: entry.waitTimeoutMs });
        default:
          return client.analyze(text, entry.call);
      }
    })().then(
      (result) => ({ result }),
      (error: unknown) => ({ error }),
    );
    const secrets = [apiKey, entry.client.publishableKey, ...(keys ?? [])].filter(
      (secret): secret is string => secret !== undefined,
    );

    // Each part of the outcome is reduced to what the case states, then compared whole.
    const error = "error" in outcome ? (outcome.error as detoxify.DetoxifyError) : undefined;
    const expectedError = entry.expect.error;

    expect(
      error
        ? {
            error: {
              class: error.constructor.name,
              isA:
                error instanceof
                (detoxify as unknown as Record<string, new () => unknown>)[
                  expectedError?.class ?? "DetoxifyError"
                ]!,
              code: error.code,
              status: error.status,
              ...(expectedError?.message === undefined ? {} : { message: error.message }),
              helpUrl: error.helpUrl,
              details: error.details,
              retryAfter: error.retryAfter,
              leaksKey: secrets.some(
                (secret) =>
                  String(error).includes(secret) || JSON.stringify(error).includes(secret),
              ),
            },
          }
        : outcome,
    ).toEqual(
      expectedError
        ? { error: { ...expectedError, isA: true, leaksKey: false } }
        : {
            result:
              entry.expect.results ??
              entry.expect.publishableKey ??
              entry.expect.submission ??
              entry.expect.submissions ??
              entry.expect.asyncResult ??
              entry.expect.result,
          },
    );

    const planned = entry.expect.delays ?? [];

    expect(
      delays.map((seconds, retry) =>
        planned[retry] === "backoff" && seconds >= 0.25 * 2 ** retry && seconds <= 0.75 * 2 ** retry
          ? "backoff"
          : seconds,
      ),
    ).toEqual(planned);

    const requests = (await (
      await fetch(`${server.url}/_requests/${entry.name}`)
    ).json()) as Recorded[];
    const authorization = requests[0]?.headers.authorization ?? null;

    expect({
      attempts: entry.expect.attempts === null ? null : requests.length,
      authorization,
    }).toEqual({
      attempts: entry.expect.attempts,
      authorization:
        entry.expect.request && "authorization" in entry.expect.request
          ? entry.expect.request.authorization
          : authorization,
    });
    if (entry.expect.keyFetches !== undefined) expect(keyFetches).toBe(entry.expect.keyFetches);
    if (entry.expect.authorizations) {
      expect(requests.map((request) => request.headers.authorization)).toEqual(
        entry.expect.authorizations,
      );
    }

    if (entry.expect.deviceProofs === undefined) {
      expect(requests.filter((request) => request.headers.dpop !== undefined)).toEqual([]);
    } else {
      expect(requests.map((request) => request.deviceProof)).toEqual(
        Array.from({ length: entry.expect.deviceProofs }, () => ({
          valid: true,
          problem: null,
          thumbprint: deviceKey!.thumbprint,
          jti: expect.any(String),
        })),
      );
      expect(new Set(requests.map((request) => request.deviceProof!.jti)).size).toBe(
        entry.expect.deviceProofs,
      );
    }

    const shape = (request: Recorded) => ({
      method: request.method,
      path: request.path,
      json: /^application\/json/.test(request.headers["content-type"] ?? ""),
      userAgent: new RegExp(userAgent).test(request.headers["user-agent"] ?? ""),
    });

    if (entry.method === "createPublishableKey") {
      expect(requests.map(shape)).toEqual(
        requests.map(() => ({
          method: "POST",
          path: "/v1/publishable-keys",
          json: true,
          userAgent: true,
        })),
      );
      for (const request of requests) {
        expect(JSON.parse(request.body)).toEqual(entry.expect.request?.body ?? {});
      }

      return;
    }

    if (entry.method === "getResult" || entry.method === "waitForResult") {
      // A GET for the id as one segment of the path, with the key, and nothing in a body.
      expect(
        requests.map((request) => ({
          body: request.body,
          method: request.method,
          path: request.path,
          userAgent: new RegExp(userAgent).test(request.headers["user-agent"] ?? ""),
        })),
      ).toEqual(
        requests.map(() => ({
          body: "",
          method: "GET",
          path: entry.expect.request?.path ?? `/v1/results/${entry.id}`,
          userAgent: true,
        })),
      );

      return;
    }

    const submitting = entry.method === "submit" || entry.method === "submitLarge";
    const bodies = requests.map(
      (request) =>
        JSON.parse(request.body) as { text: string; model?: string; environment?: string },
    );

    if (entry.expect.request?.body !== undefined) {
      expect(bodies[0]).toEqual(entry.expect.request.body);
    }

    // An environment is sent by submit, the one the call named, and by nothing else.
    expect(bodies.map((body) => body.environment)).toEqual(
      requests.map(() => (submitting ? entry.environment : undefined)),
    );
    const sent = bodies.map((body) => body.text);
    // The model in force: the call's, else the client's, else none, and then none is sent.
    const model = entry.call?.model ?? entry.client.model;

    expect(bodies.map((body) => body.model ?? null)).toEqual(
      entry.expect.models ?? requests.map(() => model ?? null),
    );

    expect(
      requests.map((request, index) => ({
        ...shape(request),
        text: sent[index],
        keys: Object.keys(JSON.parse(request.body) as object),
      })),
    ).toEqual(
      requests.map((_, index) => ({
        text: entry.expect.segments ? sent[index] : text,
        method: "POST",
        path: "/v1/analyze",
        json: true,
        userAgent: true,
        keys: [
          "text",
          ...(model === undefined ? [] : ["model"]),
          ...(submitting ? ["environment"] : []),
        ],
      })),
    );

    if (entry.expect.segments) {
      expect(sent.map((segment) => segment.length)).toEqual(entry.expect.segments);
      expect(text.startsWith(sent.join(""))).toBe(true);
    }
  });
});
