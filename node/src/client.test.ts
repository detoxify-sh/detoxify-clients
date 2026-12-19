import { readdirSync, readFileSync } from "node:fs";

import { afterEach, describe, expect, it, vi } from "vitest";

import {
  AuthenticationError,
  createDeviceKey,
  deviceKeyFrom,
  Detoxify,
  DetoxifyError,
  NetworkError,
  VERSION,
} from "./index.js";

const ok = () =>
  new Response(
    JSON.stringify({
      model: "detoxify",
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

  it("returns a seventh score from a model that has one, the highest among segments", async () => {
    const seven = (sexual_explicit: number) => ({
      model: "unbiased",
      scores: {
        identity_attack: 0.1,
        insult: 0.1,
        obscene: 0.1,
        severe_toxicity: 0.1,
        sexual_explicit,
        threat: 0.1,
        toxicity: 0.1,
      },
    });
    const answers = [seven(0.2), seven(0.7)];
    const client = new Detoxify({
      apiKey: "dtx_test_0123456789abcdef",
      cache: false,
      fetch: async () => new Response(JSON.stringify(answers.shift())),
      model: "unbiased",
    });
    // Longer than the model takes at once, so it is sent as two segments.
    const text = `${"a".repeat(1_500)} ${"b".repeat(1_500)}`;

    expect((await client.analyze(text)).scores.sexual_explicit).toBe(0.7);
    expect(answers).toEqual([]);
  });

  it("keeps each model's answer for a text apart, and no model's with the default's", async () => {
    const bodies: { text: string; model?: string }[] = [];
    const client = new Detoxify({
      fetch: async (_: unknown, init?: RequestInit) => {
        const body = JSON.parse(init!.body as string) as { text: string; model?: string };

        bodies.push(body);

        return body.model === "textdetox"
          ? new Response(JSON.stringify({ model: "textdetox", scores: { toxicity: 0.9 } }))
          : ok();
      },
    });

    for (let round = 0; round < 2; round++) {
      expect((await client.analyze("hi")).model).toBe("detoxify");
      expect((await client.analyze("hi", { model: "textdetox" })).scores).toEqual({
        toxicity: 0.9,
      });
      expect(Object.keys((await client.analyze("hi", { model: "detoxify" })).scores)).toHaveLength(
        6,
      );
    }
    // A text that looks like a model and a text is still only a text.
    await client.analyze("9:textdetoxhi");

    expect(bodies).toEqual([
      { text: "hi" },
      { model: "textdetox", text: "hi" },
      { text: "9:textdetoxhi" },
    ]);
  });

  it("takes a model for every call, which a call may replace, and refuses one that is not a name", async () => {
    const models: unknown[] = [];
    const client = new Detoxify({
      cache: false,
      fetch: async (_: unknown, init?: RequestInit) => {
        models.push((JSON.parse(init!.body as string) as { model?: string }).model);

        return new Response(JSON.stringify({ model: "textdetox", scores: { toxicity: 0.9 } }));
      },
      model: "textdetox",
    });

    expect(client.model).toBe("textdetox");
    await client.analyze("hi");
    await client.analyze("hi", { model: "another" });
    expect(models).toEqual(["textdetox", "another"]);
    expect(() => new Detoxify({ model: "" })).toThrow(DetoxifyError);
    expect(() => new Detoxify({ model: 7 as unknown as string })).toThrow(DetoxifyError);
    await expect(client.analyze("hi", { model: "" })).rejects.toThrow(DetoxifyError);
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

describe("asynchronous calls", () => {
  const accepted = (id: string) =>
    new Response(JSON.stringify({ environment: "production", id, status: "pending" }), {
      status: 202,
    });

  it("never answer submit from the cache, and never fill it", async () => {
    const sent: string[] = [];
    const client = new Detoxify({
      apiKey: "dtx_test",
      fetch: async (_: unknown, init?: RequestInit) => {
        const body = JSON.parse(String(init!.body)) as { environment?: string };

        sent.push(body.environment ?? "none");

        return body.environment ? accepted("a".repeat(64)) : ok();
      },
    });

    // A result in the cache is not an answer to submit: the call must reach the API.
    await client.analyze("hello");
    await client.submit("hello", { environment: "production" });
    await client.submit("hello", { environment: "production" });
    expect(sent).toEqual(["none", "production", "production"]);

    // And a submission is not a result: analyze of a text only submitted still asks.
    await client.submit("another", { environment: "production" });
    await client.analyze("another");
    expect(sent.slice(3)).toEqual(["production", "none"]);
  });

  it("send a GET with no body and no content type for a result", async () => {
    const requests: RequestInit[] = [];
    const client = new Detoxify({
      apiKey: "dtx_test",
      fetch: async (_: unknown, init?: RequestInit) => {
        requests.push(init!);

        return new Response(JSON.stringify({ id: "abc", status: "pending" }));
      },
    });

    expect(await client.getResult("abc")).toEqual({ id: "abc", status: "pending" });
    expect(requests[0]!.method).toBe("GET");
    expect(requests[0]!.body).toBeUndefined();
    expect(requests[0]!.headers).not.toHaveProperty("content-type");
    expect(requests[0]!.headers).toHaveProperty("authorization", "Bearer dtx_test");
  });

  it("refuse a call that names no environment, a text or an id that is not a string, before sending", async () => {
    const client = new Detoxify({
      apiKey: "dtx_test",
      fetch: async () => {
        throw new Error("nothing should be sent");
      },
    });

    for (const attempt of [
      () => client.submit("hello", {} as never),
      () => client.submit("hello", undefined as never),
      () => client.submit("hello", { environment: "" }),
      () => client.submit(5 as never, { environment: "production" }),
      () => client.submitLarge("hello", { environment: 7 } as never),
      () => client.getResult(""),
      () => client.getResult(undefined as never),
    ]) {
      await expect(attempt()).rejects.toThrow(TypeError);
    }
  });

  it("stop waiting when the caller cancels", async () => {
    const controller = new AbortController();
    const client = new Detoxify({
      apiKey: "dtx_test",
      fetch: async () => new Response(JSON.stringify({ id: "abc", status: "pending" })),
      sleep: async () => controller.abort(new Error("enough")),
    });

    await expect(client.waitForResult("abc", { signal: controller.signal })).rejects.toThrow(
      "enough",
    );
  });

  it("say how long it waited when it gives up", async () => {
    const client = new Detoxify({
      apiKey: "dtx_test",
      fetch: async () => new Response(JSON.stringify({ id: "abc", status: "pending" })),
      sleep: async () => {},
    });

    await expect(client.waitForResult("abc", { timeoutMs: 1_000 })).rejects.toMatchObject({
      code: "wait_timeout",
      message: expect.stringContaining("0.5 seconds"),
      status: null,
    });
  });
});

describe("client mode", () => {
  const expired = () =>
    new Response(
      JSON.stringify({ error: { code: "publishable_key_expired", message: "Expired." } }),
      { status: 401 },
    );
  const saved = process.env.DETOXIFY_API_KEY;

  afterEach(() => {
    vi.unstubAllGlobals();
    if (saved === undefined) delete process.env.DETOXIFY_API_KEY;
    else process.env.DETOXIFY_API_KEY = saved;
  });

  const configuration = (make: () => unknown) => {
    try {
      make();
    } catch (error) {
      return error instanceof DetoxifyError ? error.code : error;
    }

    return "no error";
  };

  it("is the default in a browser, where an API key is refused and none is read", async () => {
    process.env.DETOXIFY_API_KEY = "dtx_from_env";
    vi.stubGlobal("window", {});
    vi.stubGlobal("document", {});
    const headers: Record<string, string>[] = [];
    const fetch = async (_: unknown, init?: RequestInit) => {
      headers.push(init!.headers as Record<string, string>);

      return ok();
    };

    expect(new Detoxify({ fetch }).mode).toBe("client");
    expect(configuration(() => new Detoxify({ apiKey: "dtx_secret", fetch }))).toBe(
      "invalid_configuration",
    );

    await new Detoxify({ fetch, publishableKey: "dtxp_page" }).analyze("hi");
    await new Detoxify({ fetch }).analyze("hello");
    expect(headers[0]!.authorization).toBe("Bearer dtxp_page");
    expect(headers[1]!.authorization).toBeUndefined();
    // A page cannot usefully set it, and asking to would need the API's leave.
    expect(headers[0]!["user-agent"]).toBeUndefined();
  });

  it("is server anywhere else, and can be asked for in a browser too", () => {
    expect(new Detoxify().mode).toBe("server");
    vi.stubGlobal("window", {});
    vi.stubGlobal("document", {});
    expect(new Detoxify({ mode: "server", apiKey: "dtx_k" }).mode).toBe("server");
  });

  it("is client without being asked given a publishable or device key, or in React Native", async () => {
    process.env.DETOXIFY_API_KEY = "dtx_from_env";
    expect(new Detoxify({ publishableKey: "dtxp_app" }).mode).toBe("client");
    expect(new Detoxify({ publishableKey: async () => "dtxp_app" }).mode).toBe("client");
    expect(new Detoxify({ deviceKey: await createDeviceKey() }).mode).toBe("client");
    expect(configuration(() => new Detoxify({ mode: "server", publishableKey: "dtxp_app" }))).toBe(
      "invalid_configuration",
    );
    vi.stubGlobal("navigator", { product: "ReactNative" });
    expect(new Detoxify().mode).toBe("client");
    expect(configuration(() => new Detoxify({ apiKey: "dtx_secret" }))).toBe(
      "invalid_configuration",
    );
  });

  it("refuses a mode it does not know", () => {
    expect(configuration(() => new Detoxify({ mode: "browser" as never }))).toBe(
      "invalid_configuration",
    );
  });

  it("refuses an API key from the environment that is a publishable key", () => {
    process.env.DETOXIFY_API_KEY = "dtxp_misplaced";
    expect(configuration(() => new Detoxify())).toBe("invalid_configuration");
  });

  it("never puts a refused key in the error", () => {
    for (const make of [
      () => new Detoxify({ mode: "client", apiKey: "dtx_secret_value" }),
      () => new Detoxify({ mode: "client", publishableKey: "dtx_secret_value" }),
      () => new Detoxify({ apiKey: "dtxp_secret_value" }),
    ]) {
      const error = (() => {
        try {
          make();
        } catch (thrown) {
          return thrown;
        }
      })();

      expect(String(error)).not.toContain("secret_value");
    }
  });

  it("fetches a key once for calls made together, and keeps it for later ones", async () => {
    let fetches = 0;
    const seen: string[] = [];
    const client = new Detoxify({
      cache: false,
      fetch: async (_: unknown, init?: RequestInit) => {
        seen.push((init!.headers as Record<string, string>).authorization!);

        return ok();
      },
      mode: "client",
      publishableKey: async () => {
        fetches += 1;
        await new Promise((resolve) => setTimeout(resolve, 5));

        return `dtxp_${fetches}`;
      },
    });

    await Promise.all([client.analyze("a"), client.analyze("b"), client.analyze("c")]);
    await client.analyze("d");

    expect(fetches).toBe(1);
    expect(seen).toEqual(Array.from({ length: 4 }, () => "Bearer dtxp_1"));
  });

  it("replaces an expired key once for calls that find it expired together", async () => {
    let fetches = 0;
    const client = new Detoxify({
      cache: false,
      fetch: async (_: unknown, init?: RequestInit) =>
        (init!.headers as Record<string, string>).authorization === "Bearer dtxp_1"
          ? expired()
          : ok(),
      mode: "client",
      publishableKey: async () => `dtxp_${(fetches += 1)}`,
    });

    await Promise.all([client.analyze("a"), client.analyze("b"), client.analyze("c")]);

    expect(fetches).toBe(2);
  });

  it("refuses an API key its key function returns, without sending it", async () => {
    let calls = 0;
    const client = new Detoxify({
      fetch: async () => {
        calls += 1;

        return ok();
      },
      mode: "client",
      publishableKey: () => "dtx_leaked_from_the_server",
    });
    const error = await client.analyze("hi").catch((thrown: unknown) => thrown);

    expect((error as DetoxifyError).code).toBe("invalid_configuration");
    expect(String(error)).not.toContain("leaked");
    expect(calls).toBe(0);
  });

  it("passes on what its key function throws, and asks again next time", async () => {
    let fail = true;
    const client = new Detoxify({
      fetch: async () => ok(),
      mode: "client",
      publishableKey: () => {
        if (fail) throw new Error("your server said no");

        return "dtxp_ok";
      },
    });

    await expect(client.analyze("hi")).rejects.toThrow("your server said no");
    fail = false;
    await expect(client.analyze("hi")).resolves.toBeDefined();
  });

  it("raises an expired fixed key as an AuthenticationError", async () => {
    const client = new Detoxify({
      fetch: async () => expired(),
      mode: "client",
      publishableKey: "dtxp_fixed",
    });

    await expect(client.analyze("hi")).rejects.toBeInstanceOf(AuthenticationError);
  });
});

describe("a device key", () => {
  it("has a private key nothing can read, and a thumbprint that survives being stored", async () => {
    const device = await createDeviceKey();
    const restored = await deviceKeyFrom(device.keyPair);

    expect(device.keyPair.privateKey.extractable).toBe(false);
    expect(device.thumbprint).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect(restored.thumbprint).toBe(device.thumbprint);
    expect(Object.keys(device.publicJwk).sort()).toEqual(["crv", "kty", "x", "y"]);
    expect((await createDeviceKey()).thumbprint).not.toBe(device.thumbprint);
  });

  it("is refused if it is not a P-256 signing key", async () => {
    const other = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-384" }, false, [
      "sign",
      "verify",
    ])) as { privateKey: CryptoKey; publicKey: CryptoKey };

    await expect(deviceKeyFrom(other)).rejects.toThrow(/P-256/);
  });

  it("is for client mode only, and signs nothing without a publishable key", async () => {
    const device = await createDeviceKey();
    const headers: Record<string, string>[] = [];

    expect(() => new Detoxify({ apiKey: "dtx_k", deviceKey: device })).toThrow(/client mode/);

    await new Detoxify({
      deviceKey: device,
      fetch: async (_: unknown, init?: RequestInit) => {
        headers.push(init!.headers as Record<string, string>);

        return ok();
      },
      mode: "client",
    }).analyze("hi");
    expect(headers[0]!.dpop).toBeUndefined();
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
    for (const file of readdirSync(new URL("src/", root), { recursive: true }) as string[]) {
      if (!file.endsWith(".ts")) continue;
      const source = readFileSync(new URL(`src/${file}`, root), "utf8");

      expect(source, file).not.toMatch(/from "@detox\//);
    }
  });
});
