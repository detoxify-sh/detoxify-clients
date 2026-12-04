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
  client: { apiKey?: string; maxRetries?: number; timeoutMs?: number; splitLongTexts?: boolean };
  method?: "analyze" | "analyzeSegments";
  text: string;
  repeat?: { unit: string; times: number }[];
  expect: {
    result?: unknown;
    results?: unknown[];
    segments?: number[];
    error?: Expected;
    attempts: number | null;
    delays?: (number | "backoff")[];
    request?: { authorization?: string | null };
  };
}

interface Recorded {
  method: string;
  path: string;
  headers: Record<string, string | undefined>;
  body: string;
}

const { apiKey, userAgent, maxTextLength, cases } = CASES as {
  apiKey: string;
  userAgent: string;
  maxTextLength: number;
  cases: Case[];
};

/** A case's text: its `text`, then each of its `repeat` runs. */
const textOf = (entry: Case) =>
  entry.text + (entry.repeat ?? []).map((run) => run.unit.repeat(run.times)).join("");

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
  });

  it.each(cases.map((entry) => [entry.name, entry] as const))("%s", async (_, entry) => {
    await fetch(`${server.url}/_requests/${entry.name}`, { method: "DELETE" });
    if (entry.env?.DETOXIFY_API_KEY) process.env.DETOXIFY_API_KEY = entry.env.DETOXIFY_API_KEY;
    else delete process.env.DETOXIFY_API_KEY;

    const delays: number[] = [];
    const client = new detoxify.Detoxify({
      apiKey: entry.client.apiKey,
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
    const text = textOf(entry);
    const outcome = await (
      entry.method === "analyzeSegments" ? client.analyzeSegments(text) : client.analyze(text)
    ).then(
      (result) => ({ result }),
      (error: unknown) => ({ error }),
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
              leaksKey: String(error).includes(apiKey) || JSON.stringify(error).includes(apiKey),
            },
          }
        : outcome,
    ).toEqual(
      expectedError
        ? { error: { ...expectedError, isA: true, leaksKey: false } }
        : { result: entry.expect.results ?? entry.expect.result },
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
    const sent = requests.map((request) => (JSON.parse(request.body) as { text: string }).text);

    expect(
      requests.map((request, index) => ({
        text: sent[index],
        method: request.method,
        path: request.path,
        json: /^application\/json/.test(request.headers["content-type"] ?? ""),
        userAgent: new RegExp(userAgent).test(request.headers["user-agent"] ?? ""),
        keys: Object.keys(JSON.parse(request.body) as object),
      })),
    ).toEqual(
      requests.map((_, index) => ({
        text: entry.expect.segments ? sent[index] : text,
        method: "POST",
        path: "/v1/analyze",
        json: true,
        userAgent: true,
        keys: ["text"],
      })),
    );

    if (entry.expect.segments) {
      expect(sent.map((segment) => segment.length)).toEqual(entry.expect.segments);
      expect(text.startsWith(sent.join(""))).toBe(true);
    }
  });
});
