/**
 * Plays every case in ../../conformance/cases.json against detoxify.sh, under every shell
 * found, here and on each machine in DETOXIFY_TEST_HOSTS (see support.mjs).
 *
 * The shell tells kinds of error apart by exit status, so a case's error class is checked
 * as a status and as the `kind` in the error it prints.
 */
import assert from "node:assert/strict";
import { after, describe, test } from "node:test";

import { CASES, startConformanceServer } from "../../conformance/server.mjs";
import { scriptSource, startMachines } from "./support.mjs";

const EXIT_STATUS = {
  DetoxifyError: 10,
  InvalidRequestError: 11,
  AuthenticationError: 12,
  QuotaExceededError: 13,
  AccountSuspendedError: 14,
  RateLimitError: 15,
  ServiceUnavailableError: 16,
  NetworkError: 17,
};

const given = process.env.DETOXIFY_CONFORMANCE_URL?.replace(/\/+$/, "");
const own = given ? null : await startConformanceServer();
const server = given ?? own.url;
const machines = await startMachines(server);
const userAgent = new RegExp(CASES.userAgent);

after(async () => {
  for (const machine of machines) await machine.stop();
  await own?.close();
});

test("the script carries the API's longest text", () => {
  assert.equal(Number(/^MAX_TEXT_LENGTH=(\d+)$/m.exec(scriptSource)?.[1]), CASES.maxTextLength);
});

function textOf(entry) {
  return entry.text + (entry.repeat ?? []).map(({ unit, times }) => unit.repeat(times)).join("");
}

async function play(machine, shell, entry) {
  const text = textOf(entry);
  const { client, expect } = entry;

  await fetch(`${server}/_requests/${entry.name}`, { method: "DELETE" });

  // Port 1 is never listened on, here or on the machine under test.
  const args = [
    "--base-url",
    entry.connect === "refused" ? "http://127.0.0.1:1" : `${machine.url}/case/${entry.name}`,
  ];

  if (client.apiKey !== undefined) args.push("--api-key", client.apiKey);
  if (client.maxRetries !== undefined) args.push("--retries", String(client.maxRetries));
  if (client.timeoutMs !== undefined) args.push("--timeout", String(client.timeoutMs / 1000));
  if (client.splitLongTexts === false) args.push("--no-split");
  if (entry.method === "analyzeSegments") args.push("--segments");

  // A short text is an argument, as people give one; a long one arrives on standard input.
  const short = Buffer.byteLength(text) < 2000;
  const ran = await machine.run(shell, {
    args: short ? [...args, "--", text] : args,
    stdin: short ? undefined : text,
    env: entry.env ?? {},
  });

  for (const output of [ran.stdout, ran.stderr]) {
    assert.ok(!output.includes(CASES.apiKey), "the output holds the API key");
  }

  if (expect.error) {
    const wanted = expect.error;

    assert.equal(ran.stdout, "", "an error prints nothing on standard output");
    assert.equal(ran.status, EXIT_STATUS[wanted.class], ran.stderr);
    const { error } = JSON.parse(ran.stderr);

    assert.equal(`${error.kind}Error`, wanted.class);
    assert.equal(error.code, wanted.code);
    assert.equal(error.status, wanted.status);
    assert.equal(error.help_url, wanted.helpUrl);
    assert.deepEqual(error.details, wanted.details);
    assert.equal(error.retry_after, wanted.retryAfter);
    if (wanted.message !== undefined) assert.equal(error.message, wanted.message);
  } else {
    assert.equal(ran.status, 0, ran.stderr);
    assert.equal(ran.stderr, "");
    assert.deepEqual(JSON.parse(ran.stdout), expect.results ?? expect.result);
  }

  if (expect.delays) {
    assert.equal(ran.waits.length, expect.delays.length, `waits: ${ran.waits}`);
    expect.delays.forEach((wanted, index) => {
      if (wanted === "backoff") {
        assert.ok(
          ran.waits[index] >= 0.25 * 2 ** index && ran.waits[index] <= 0.75 * 2 ** index,
          `wait ${index} was ${ran.waits[index]}`,
        );
      } else {
        assert.equal(ran.waits[index], wanted);
      }
    });
  }

  const requests = await (await fetch(`${server}/_requests/${entry.name}`)).json();

  if (expect.attempts !== null && expect.attempts !== undefined) {
    assert.equal(requests.length, expect.attempts);
  }
  if (expect.request) {
    assert.equal(requests[0].headers.authorization ?? null, expect.request.authorization);
  }

  const sent = requests.map((request) => {
    assert.equal(request.method, "POST");
    assert.equal(request.path, "/v1/analyze");
    assert.match(request.headers["content-type"], /^application\/json/);
    assert.match(request.headers["user-agent"], userAgent);
    const body = JSON.parse(request.body);

    assert.deepEqual(Object.keys(body), ["text"]);

    return body.text;
  });

  if (expect.segments) {
    assert.deepEqual(
      sent.map((segment) => segment.length),
      expect.segments,
    );
    assert.ok(text.startsWith(sent.join("")), "the segments are not the start of the text");
  } else {
    for (const segment of sent) assert.equal(segment, text);
  }
}

for (const machine of machines) {
  for (const shell of machine.shells) {
    describe(`${machine.name}: ${shell}`, () => {
      for (const entry of CASES.cases) {
        test(entry.name, () => play(machine, shell, entry));
      }
    });
  }
}
