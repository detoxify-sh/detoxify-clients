import { readdirSync, readFileSync } from "node:fs";

import { afterEach, describe, expect, it } from "vitest";

import { Detoxify, DetoxifyError, NetworkError, VERSION } from "./index.js";

const ok = () =>
  new Response(
    JSON.stringify({
      model: "original",
      scores: {
        toxicity: 0.1,
        severe_toxicity: 0.1,
        obscene: 0.1,
        threat: 0.1,
        insult: 0.1,
        identity_attack: 0.1,
      },
    }),
    { status: 200 },
  );

describe("Detoxify", () => {
  const saved = process.env.DETOXIFY_API_KEY;

  afterEach(() => {
    if (saved === undefined) delete process.env.DETOXIFY_API_KEY;
    else process.env.DETOXIFY_API_KEY = saved;
  });

  it("calls the production API by default, and trims a trailing slash from another", async () => {
    const urls: string[] = [];
    const fetch = async (url: string | URL | Request) => {
      urls.push(String(url));

      return ok();
    };

    await new Detoxify({ fetch }).analyze("hi");
    await new Detoxify({ fetch, baseUrl: "https://api.example.test/" }).analyze("hi");
    expect(urls).toEqual([
      "https://api.detoxify.sh/v1/analyze",
      "https://api.example.test/v1/analyze",
    ]);
  });

  it("sends no key when given null, even with one in the environment", async () => {
    process.env.DETOXIFY_API_KEY = "dtx_from_env";
    const headers: Record<string, string>[] = [];
    const fetch = async (_: unknown, init?: RequestInit) => {
      headers.push(init!.headers as Record<string, string>);

      return ok();
    };

    await new Detoxify({ fetch, apiKey: null }).analyze("hi");
    await new Detoxify({ fetch }).analyze("hi");
    expect(headers[0]!.authorization).toBeUndefined();
    expect(headers[1]!.authorization).toBe("Bearer dtx_from_env");
  });

  it("refuses something other than a string before calling", async () => {
    let called = false;
    const client = new Detoxify({
      fetch: async () => {
        called = true;

        return ok();
      },
    });

    await expect(client.analyze(42 as unknown as string)).rejects.toThrow(TypeError);
    expect(called).toBe(false);
  });

  it("passes the caller's cancellation through as itself, without retrying", async () => {
    const controller = new AbortController();
    let calls = 0;
    const client = new Detoxify({
      fetch: async (_, init) => {
        calls++;
        controller.abort(new Error("stopped by the caller"));
        init!.signal!.throwIfAborted();

        return ok();
      },
    });

    await expect(client.analyze("hi", { signal: controller.signal })).rejects.toThrow(
      "stopped by the caller",
    );
    expect(calls).toBe(1);
  });

  it("keeps the network failure as the cause", async () => {
    const failure = new TypeError("fetch failed");
    const error = await new Detoxify({
      maxRetries: 0,
      fetch: async () => {
        throw failure;
      },
    })
      .analyze("hi")
      .catch((caught: unknown) => caught);

    expect(error).toBeInstanceOf(NetworkError);
    expect(error).toBeInstanceOf(DetoxifyError);
    expect((error as Error).cause).toBe(failure);
  });

  it("reads Retry-After as an HTTP date too", async () => {
    const delays: number[] = [];
    let calls = 0;
    const client = new Detoxify({
      sleep: async (milliseconds) => {
        delays.push(milliseconds);
      },
      fetch: async () =>
        calls++ === 0
          ? new Response(JSON.stringify({ error: { code: "rate_limited", message: "Slow." } }), {
              status: 429,
              headers: { "retry-after": new Date(Date.now() + 5_000).toUTCString() },
            })
          : ok(),
    });

    await client.analyze("hi");
    expect(delays[0]).toBeGreaterThanOrEqual(4_000);
    expect(delays[0]).toBeLessThanOrEqual(6_000);
  });
});

describe("the cache", () => {
  /** A fetch that answers each call with the next response, and counts the texts it was sent. */
  function recording(...responses: (() => Response)[]) {
    const texts: string[] = [];
    const fetch = async (_: unknown, init?: RequestInit) => {
      texts.push((JSON.parse(init!.body as string) as { text: string }).text);

      return (responses[texts.length - 1] ?? responses.at(-1)!)();
    };

    return { fetch, texts };
  }

  const invalid = () =>
    new Response(JSON.stringify({ error: { code: "invalid_request", message: "No." } }), {
      status: 400,
    });

  it("answers the same text again from memory, by default", async () => {
    const { fetch, texts } = recording(ok);
    const client = new Detoxify({ fetch });

    const first = await client.analyze("hi");
    const second = await client.analyze("hi");

    expect(second).toEqual(first);
    expect(texts).toEqual(["hi"]);
  });

  it("calls the API for a different text", async () => {
    const { fetch, texts } = recording(ok);
    const client = new Detoxify({ fetch });

    await client.analyze("hi");
    await client.analyze("hi ");
    await client.analyze("Hi");
    expect(texts).toEqual(["hi", "hi ", "Hi"]);
  });

  it("does not keep an error", async () => {
    const { fetch, texts } = recording(invalid, ok);
    const client = new Detoxify({ fetch });

    await expect(client.analyze("hi")).rejects.toThrow(DetoxifyError);
    await client.analyze("hi");
    await client.analyze("hi");
    expect(texts).toEqual(["hi", "hi"]);
  });

  it("is off with false, null or maxSize 0", async () => {
    for (const cache of [false, null, { maxSize: 0 }] as const) {
      const { fetch, texts } = recording(ok);
      const client = new Detoxify({ fetch, cache });

      await client.analyze("hi");
      await client.analyze("hi");
      expect(texts, JSON.stringify(cache)).toEqual(["hi", "hi"]);
    }
  });

  it("follows the size and age it is given", async () => {
    let now = 0;
    const { fetch, texts } = recording(ok);
    const client = new Detoxify({ fetch, cache: { maxSize: 1, maxAgeMs: 1000, now: () => now } });

    await client.analyze("a");
    await client.analyze("b");
    await client.analyze("a");
    now += 999;
    await client.analyze("a");
    now += 1;
    await client.analyze("a");
    expect(texts).toEqual(["a", "b", "a", "a"]);
  });

  it("keeps its own copy, so a caller changing a result changes no other", async () => {
    const { fetch } = recording(ok);
    const client = new Detoxify({ fetch });

    const first = await client.analyze("hi");

    first.scores.toxicity = 0.9;
    const second = await client.analyze("hi");

    expect(second.scores.toxicity).toBe(0.1);
    second.scores.insult = 0.9;
    expect((await client.analyze("hi")).scores.insult).toBe(0.1);
  });

  it("refuses settings that make no sense when the client is made", () => {
    expect(() => new Detoxify({ cache: { maxSize: -1 } })).toThrow(RangeError);
    expect(() => new Detoxify({ cache: { maxAgeMs: 0 } })).toThrow(RangeError);
  });
});

describe("the package", () => {
  const root = new URL("../", import.meta.url);
  const manifest = JSON.parse(readFileSync(new URL("package.json", root), "utf8")) as {
    version: string;
    dependencies?: object;
  };

  it("is the version its manifest says", () => {
    expect(VERSION).toBe(manifest.version);
  });

  it("depends on nothing, and imports nothing from this repository's private packages", () => {
    expect(manifest.dependencies).toBeUndefined();
    for (const file of readdirSync(new URL("src/", root))) {
      const source = readFileSync(new URL(`src/${file}`, root), "utf8");

      expect(source, file).not.toMatch(/from "@detox\//);
    }
  });
});
