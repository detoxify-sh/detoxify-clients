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
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";

export const CASES = JSON.parse(readFileSync(new URL("./cases.json", import.meta.url), "utf8"));

const byName = new Map(CASES.cases.map((entry) => [entry.name, entry]));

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
