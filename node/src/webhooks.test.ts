import { describe, expect, it } from "vitest";

import FILE from "../../conformance/webhooks.json" with { type: "json" };
import { DetoxifyError, resultId, verifyWebhook } from "./index.js";

// As the file's own `$comment` describes it; the JSON's inferred type is a union per vector.
const VECTORS = FILE as unknown as {
  resultIds: { name: string; text: string; model: string | null; id: string }[];
  signatures: { secret: string; id: string; timestamp: number; body: string; signature: string }[];
  verifications: {
    name: string;
    secret: string;
    headers: Record<string, string>;
    body: string;
    now: number;
    toleranceSeconds?: number;
    valid: boolean;
    event?: unknown;
  }[];
};

/*
 * `webhooks.json` is what every client must do with no request: a result's id, and checking
 * a delivery. This client is checked against every vector in it.
 */
describe("resultId", () => {
  it.each(VECTORS.resultIds.map((vector) => [vector.name, vector] as const))(
    "%s",
    async (_, vector) => {
      expect(await resultId(vector.text, vector.model ?? undefined)).toBe(vector.id);
    },
  );

  it("takes only a string", async () => {
    await expect(resultId(5 as unknown as string)).rejects.toThrow(TypeError);
  });
});

describe("verifyWebhook", () => {
  const options = (vector: { now: number; toleranceSeconds?: number }) => ({
    now: vector.now,
    ...(vector.toleranceSeconds === undefined ? {} : { toleranceSeconds: vector.toleranceSeconds }),
  });

  it.each(VECTORS.verifications.map((vector) => [vector.name, vector] as const))(
    "%s",
    async (_, vector) => {
      const outcome = await verifyWebhook(
        vector.secret,
        vector.headers,
        vector.body,
        options(vector),
      ).then(
        (event) => ({ event }),
        (error: unknown) => ({ error }),
      );

      if (vector.valid) {
        expect(outcome).toEqual({ event: vector.event });

        return;
      }

      const error = (outcome as { error: DetoxifyError }).error;

      expect(error).toBeInstanceOf(DetoxifyError);
      expect({ code: error.code, name: error.name, status: error.status }).toEqual({
        code: "invalid_webhook",
        name: "DetoxifyError",
        status: null,
      });
      // Nothing an attacker could use, or a log should not hold.
      expect(error.message).not.toContain(vector.secret);
    },
  );

  it("signs as the vectors say, whichever way the body and the headers are held", async () => {
    const [vector] = VECTORS.verifications;
    const headers = vector!.headers;
    const event = vector!.event;
    const at = { now: vector!.now };

    // The body as bytes, as a server that has not decoded it holds it.
    expect(
      await verifyWebhook(vector!.secret, headers, new TextEncoder().encode(vector!.body), at),
    ).toEqual(event);
    // Headers as the Fetch API holds them, and as Node's http does (a list for a repeat).
    expect(await verifyWebhook(vector!.secret, new Headers(headers), vector!.body, at)).toEqual(
      event,
    );
    expect(
      await verifyWebhook(
        vector!.secret,
        Object.fromEntries(Object.entries(headers).map(([name, value]) => [name, [value]])),
        vector!.body,
        at,
      ),
    ).toEqual(event);
  });

  it("uses the clock when not told the time, so an old delivery is refused", async () => {
    const [vector] = VECTORS.verifications;

    await expect(
      verifyWebhook(vector!.secret, vector!.headers, vector!.body),
    ).rejects.toMatchObject({ code: "invalid_webhook" });
  });

  it("refuses to check anything without a secret", async () => {
    const [vector] = VECTORS.verifications;

    await expect(verifyWebhook("", vector!.headers, vector!.body)).rejects.toMatchObject({
      code: "invalid_configuration",
    });
  });

  it.each(VECTORS.signatures.map((vector, index) => [index, vector] as const))(
    "accepts signature %s of the vectors",
    async (_, vector) => {
      const delivery = verifyWebhook(
        vector.secret,
        {
          "webhook-id": vector.id,
          "webhook-signature": vector.signature,
          "webhook-timestamp": String(vector.timestamp),
        },
        vector.body,
        { now: vector.timestamp },
      );

      // Genuine: whether it is also an event is the body's affair.
      await expect(
        delivery.then(
          () => "genuine",
          (error: DetoxifyError) => error.message,
        ),
      ).resolves.toMatch(/^genuine$|is not an event/);
    },
  );
});
