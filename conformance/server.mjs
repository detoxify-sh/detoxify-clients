#!/usr/bin/env node
/**
 * A stand-in for the API that plays the cases in cases.json, for every client's conformance
 * runner.
 *
 * A client pointed at `<server>/case/<name>` gets that case's responses in order, one per
 * request, the last repeating. The server records each request it receives; a runner reads
 * them at `GET /_requests/<name>` and clears them (and rewinds the case) with
 * `DELETE /_requests/<name>` before playing it.
 *
 * Run alone, it listens on PORT (default: any free port) and prints its URL on the first line
 * of standard output, then serves until killed.
 */
import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";

export const CASES = JSON.parse(readFileSync(new URL("./cases.json", import.meta.url), "utf8"));

const byName = new Map(CASES.cases.map((entry) => [entry.name, entry]));

const base64url = (text) => Buffer.from(text, "base64url");

/**
 * Checks a request's DPoP proof (see the cases' comment for what one is), as the API would
 * for a device-locked publishable key. Returns what a runner compares: whether it holds,
 * what is wrong if not, the signing key's RFC 7638 thumbprint and the proof's own id.
 */
export function checkDeviceProof(proof, { method, url, authorization, now = Date.now() }) {
  const fail = (problem) => ({ valid: false, problem, thumbprint: null, jti: null });
  const parts = proof.split(".");

  if (parts.length !== 3) return fail("not three parts");

  let header;
  let payload;

  try {
    header = JSON.parse(base64url(parts[0]).toString("utf8"));
    payload = JSON.parse(base64url(parts[1]).toString("utf8"));
  } catch {
    return fail("header or payload is not base64url JSON");
  }

  const jwk = header.jwk;

  if (header.typ !== "dpop+jwt") return fail(`typ is ${header.typ}, not dpop+jwt`);
  if (header.alg !== "ES256") return fail(`alg is ${header.alg}, not ES256`);
  if (!jwk || jwk.kty !== "EC" || jwk.crv !== "P-256" || !jwk.x || !jwk.y) {
    return fail("jwk is not a P-256 public key");
  }
  if (jwk.d) return fail("jwk carries the private key");

  const signature = base64url(parts[2]);

  if (signature.length !== 64) {
    return fail(`signature is ${signature.length} bytes, not 64 (r then s, not DER)`);
  }

  let signed;

  try {
    signed = verify(
      "sha256",
      Buffer.from(`${parts[0]}.${parts[1]}`),
      {
        key: createPublicKey({
          format: "jwk",
          key: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
        }),
        dsaEncoding: "ieee-p1363",
      },
      signature,
    );
  } catch {
    signed = false;
  }

  if (!signed) return fail("signature does not verify");

  const credential = /^Bearer +(\S+)$/i.exec(authorization ?? "")?.[1] ?? "";
  const ath = createHash("sha256").update(credential).digest("base64url");

  if (payload.htm !== method) return fail(`htm is ${payload.htm}, not ${method}`);
  if (payload.htu !== url) return fail(`htu is ${payload.htu}, not ${url}`);
  if (payload.ath !== ath) return fail("ath is not the hash of the key sent");
  if (typeof payload.iat !== "number" || Math.abs(now / 1000 - payload.iat) > 60) {
    return fail("iat is not within a minute of now");
  }
  if (typeof payload.jti !== "string" || payload.jti === "") return fail("no jti");

  return {
    valid: true,
    problem: null,
    // RFC 7638: the required members, in this order, with no whitespace.
    thumbprint: createHash("sha256")
      .update(`{"crv":"P-256","kty":"EC","x":"${jwk.x}","y":"${jwk.y}"}`)
      .digest("base64url"),
    jti: payload.jti,
  };
}

/** Starts the server. Resolves to its base URL and a way to stop it. */
export async function startConformanceServer(port = 0) {
  const recorded = new Map();
  const timers = new Set();

  const server = createServer((request, response) => {
    const chunks = [];

    request.on("data", (chunk) => chunks.push(chunk));
    request.on("end", () => {
      const url = new URL(request.url ?? "/", "http://conformance");
      const control = /^\/_requests\/([^/]+)$/.exec(url.pathname);

      if (control) {
        const name = decodeURIComponent(control[1]);

        if (request.method === "DELETE") recorded.delete(name);
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify(request.method === "DELETE" ? [] : (recorded.get(name) ?? [])));

        return;
      }

      const match = /^\/case\/([^/]+)(\/.*)$/.exec(url.pathname);
      const entry = match ? byName.get(decodeURIComponent(match[1])) : undefined;

      if (!match || !entry) {
        response.writeHead(404, { "content-type": "application/json" });
        response.end(JSON.stringify({ error: { code: "not_found", message: "No such case." } }));

        return;
      }

      const requests = recorded.get(entry.name) ?? [];

      requests.push({
        method: request.method,
        path: match[2] + url.search,
        headers: request.headers,
        body: Buffer.concat(chunks).toString("utf8"),
        ...(typeof request.headers.dpop === "string"
          ? {
              deviceProof: checkDeviceProof(request.headers.dpop, {
                method: request.method,
                // As the client addressed it: without the query.
                url: `http://${request.headers.host}${url.pathname}`,
                authorization: request.headers.authorization,
              }),
            }
          : {}),
      });
      recorded.set(entry.name, requests);

      const planned = entry.responses[Math.min(requests.length, entry.responses.length) - 1];

      if (!planned) {
        response.writeHead(500);
        response.end();

        return;
      }

      const send = () => {
        if (response.destroyed) return;
        const body =
          planned.rawBody ?? (planned.body === undefined ? "" : JSON.stringify(planned.body));

        response.writeHead(planned.status, {
          "content-type": "application/json",
          ...planned.headers,
        });
        response.end(body);
      };

      if (planned.delayMs) {
        const timer = setTimeout(() => {
          timers.delete(timer);
          send();
        }, planned.delayMs);

        timers.add(timer);
      } else {
        send();
      }
    });
  });

  await new Promise((resolve) => server.listen(port, "127.0.0.1", resolve));
  const address = server.address();

  return {
    url: `http://127.0.0.1:${address.port}`,
    close: async () => {
      for (const timer of timers) clearTimeout(timer);
      server.closeAllConnections();
      await new Promise((resolve) => server.close(resolve));
    },
  };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { url } = await startConformanceServer(Number(process.env.PORT ?? 0));

  process.stdout.write(`${url}\n`);
}
