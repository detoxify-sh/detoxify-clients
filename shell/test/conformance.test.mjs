/**
 * Plays every case in ../../conformance/cases.json against detoxify.sh, under every shell
 * found, here and on each machine in DETOXIFY_TEST_HOSTS (see support.mjs).
 *
 * The shell tells kinds of error apart by exit status, so a case's error class is checked
 * as a status and as the `kind` in the error it prints.
 *
 * Where a case gives the client a function that returns publishable keys, the script is
 * given a key command: a small script that prints the next key and counts its own runs.
 * A client's model is the script's variable (DETOXIFY_MODEL) and a call's model its option
 * (--model), which is how the two are told apart on a command line.
 * The script cannot sign a device's proofs, so the cases that require them are skipped.
 *
 * The asynchronous calls are options too: `--environment` is submit (with `--split`,
 * submitLarge), `--result` is getResult, and `--result` with `--wait` is waitForResult.
 */
import assert from "node:assert/strict";
import { after, describe, test } from "node:test";

import { CASES, startConformanceServer } from "../../conformance/server.mjs";
import { quote, scriptSource, startMachines } from "./support.mjs";

const EXIT_STATUS = {
  DetoxifyError: 10,
  InvalidRequestError: 11,
  AuthenticationError: 12,
  PermissionDeniedError: 18,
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

test("the script carries each model's longest text", () => {
  const table = /^MAX_TEXT_LENGTHS="([^"]*)"$/m.exec(scriptSource)?.[1] ?? "";
  const carried = Object.fromEntries(
    table
      .split(" ")
      .filter(Boolean)
      .map((pair) => [pair.split("=")[0], Number(pair.split("=")[1])]),
  );

  assert.deepEqual(carried, CASES.maxTextLengths);
});

/** What this client lacks of the things a case may require. */
const LACKING = ["deviceProof"];

/**
 * The key command of a case with `publishableKeys`: prints the next of the keys in `keys`
 * (the last again once they run out) and keeps how often it has run in `key-fetches`.
 */
const NEXT_KEY = [
  "n=$(cat key-fetches 2>/dev/null || echo 0)",
  "n=$((n + 1))",
  'echo "$n" > key-fetches',
  "most=$(wc -l < keys)",
  '[ "$n" -le "$most" ] || n=$most',
  'sed -n "${n}p" keys',
].join("\n");

/** A mint's parameters as the options that give them. */
function mintOptions(params = {}) {
  const args = ["--create-publishable-key"];

  if (params.expiresIn !== undefined) args.push("--expires-in", String(params.expiresIn));
  for (const origin of params.allowedOrigins ?? []) args.push("--allowed-origin", origin);
  if (params.deviceKey !== undefined) args.push("--device-key", params.deviceKey);
  if (params.maxUnits !== undefined) args.push("--max-units", String(params.maxUnits));
  if (params.label !== undefined) args.push("--label", params.label);

  return args;
}

function textOf(entry) {
  return (
    (entry.text ?? "") + (entry.repeat ?? []).map(({ unit, times }) => unit.repeat(times)).join("")
  );
}

async function play(machine, shell, entry) {
  const text = textOf(entry);
  const { client, expect } = entry;
  const minting = entry.method === "createPublishableKey";
  const submitting = entry.method === "submit" || entry.method === "submitLarge";
  const asking = entry.method === "getResult" || entry.method === "waitForResult";
  const keys = client.publishableKeys;

  await fetch(`${server}/_requests/${entry.name}`, { method: "DELETE" });

  // Port 1 is never listened on, here or on the machine under test.
  const args = [
    "--base-url",
    entry.connect === "refused" ? "http://127.0.0.1:1" : `${machine.url}/case/${entry.name}`,
  ];

  if (client.apiKey !== undefined) args.push("--api-key", client.apiKey);
  if (client.mode !== undefined) args.push("--mode", client.mode);
  if (client.publishableKey !== undefined) args.push("--publishable-key", client.publishableKey);
  if (keys) args.push("--publishable-key-command", "sh ./next-key");
  if (client.maxRetries !== undefined) args.push("--retries", String(client.maxRetries));
  if (client.timeoutMs !== undefined) args.push("--timeout", String(client.timeoutMs / 1000));
  // submitLarge splits whatever the client's own setting says: on a command line it is
  // the same option, given for this run.
  if (client.splitLongTexts === false && entry.method !== "submitLarge") args.push("--no-split");
  if (entry.call?.model !== undefined) args.push("--model", entry.call.model);
  if (submitting) args.push("--environment", entry.environment);
  if (entry.method === "submitLarge") args.push("--split");
  if (asking) args.push("--result", entry.id);
  if (entry.method === "waitForResult") {
    args.push(
      entry.waitTimeoutMs === undefined ? "--wait" : `--wait=${entry.waitTimeoutMs / 1000}`,
    );
  }
  if (entry.method === "analyzeSegments") args.push("--segments");
  if (minting) args.push(...mintOptions(entry.params));

  // A short text is an argument, as people give one; a long one arrives on standard input.
  const short = Buffer.byteLength(text) < 2000;
  const ran = await machine.run(shell, {
    args: minting || asking ? args : short ? [...args, "--", text] : args,
    stdin: minting || asking || short ? undefined : text,
    env: {
      ...(client.model === undefined ? {} : { DETOXIFY_MODEL: client.model }),
      ...entry.env,
    },
    before: [
      "rm -f keys key-fetches next-key",
      ...(keys
        ? [
            `printf '%s\\n' ${keys.map(quote).join(" ")} > keys`,
            `printf '%s\\n' ${quote(NEXT_KEY)} > next-key`,
          ]
        : []),
    ].join("\n"),
  });

  // A new key is what a mint prints; nothing else may print any key.
  const secrets = [CASES.apiKey, client.publishableKey, ...(keys ?? [])].filter(Boolean);

  for (const output of minting && !expect.error ? [ran.stderr] : [ran.stdout, ran.stderr]) {
    for (const secret of secrets) assert.ok(!output.includes(secret), "the output holds a key");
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
  } else if (minting) {
    assert.equal(ran.status, 0, ran.stderr);
    assert.equal(ran.stderr, "");
    // The script names fields as the API does, as it does an error's.
    const printed = JSON.parse(ran.stdout);

    assert.deepEqual(Object.keys(printed), [
      "id",
      "key",
      "expires_at",
      "allowed_origins",
      "device_key",
      "max_units",
      "label",
    ]);
    assert.deepEqual(
      {
        id: printed.id,
        key: printed.key,
        expiresAt: printed.expires_at,
        allowedOrigins: printed.allowed_origins,
        deviceKey: printed.device_key,
        maxUnits: printed.max_units,
        label: printed.label,
      },
      expect.publishableKey,
    );
  } else {
    assert.equal(ran.status, 0, ran.stderr);
    assert.equal(ran.stderr, "");
    assert.deepEqual(
      JSON.parse(ran.stdout),
      expect.results ??
        expect.submission ??
        expect.submissions ??
        expect.asyncResult ??
        expect.result,
    );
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
  if (expect.request && "authorization" in expect.request) {
    assert.equal(requests[0].headers.authorization ?? null, expect.request.authorization);
  }
  if (expect.authorizations) {
    assert.deepEqual(
      requests.map((request) => request.headers.authorization),
      expect.authorizations,
    );
  }
  if (expect.keyFetches !== undefined) {
    const { stdout } = await machine.shell(`cat ${quote(`${machine.dir}/key-fetches`)}`);

    assert.equal(Number(stdout), expect.keyFetches);
  }

  if (asking) {
    // A GET for the id as one segment of the path, with the key, and nothing in a body.
    for (const request of requests) {
      assert.equal(request.method, "GET");
      assert.equal(request.path, expect.request?.path ?? `/v1/results/${entry.id}`);
      assert.equal(request.body, "");
      assert.equal(request.headers["content-type"], undefined);
      assert.match(request.headers["user-agent"], userAgent);
    }

    return;
  }

  const sent = requests.map((request) => {
    assert.equal(request.method, "POST");
    assert.equal(request.path, minting ? "/v1/publishable-keys" : "/v1/analyze");
    assert.match(request.headers["content-type"], /^application\/json/);
    assert.match(request.headers["user-agent"], userAgent);
    assert.equal(request.headers.dpop, undefined);
    const body = JSON.parse(request.body);

    if (minting) {
      assert.deepEqual(body, expect.request?.body ?? {});

      return null;
    }

    return body;
  });

  if (minting) return;

  // The model in force: the call's, else the client's, else none, and then none is sent.
  const model = entry.call?.model ?? client.model;

  for (const body of sent) {
    assert.deepEqual(Object.keys(body), [
      "text",
      ...(model === undefined ? [] : ["model"]),
      ...(submitting ? ["environment"] : []),
    ]);
    // An environment is sent by a submission, the one it named, and by nothing else.
    assert.equal(body.environment, submitting ? entry.environment : undefined);
  }
  if (expect.request?.body !== undefined) assert.deepEqual(sent[0], expect.request.body);
  assert.deepEqual(
    sent.map((body) => body.model ?? null),
    expect.models ?? sent.map(() => model ?? null),
  );

  if (expect.segments) {
    assert.deepEqual(
      sent.map((body) => body.text.length),
      expect.segments,
    );
    assert.ok(
      text.startsWith(sent.map((body) => body.text).join("")),
      "the segments are not the start of the text",
    );
  } else {
    for (const body of sent) assert.equal(body.text, text);
  }
}

for (const machine of machines) {
  for (const shell of machine.shells) {
    describe(`${machine.name}: ${shell}`, () => {
      for (const entry of CASES.cases) {
        const lacking = (entry.requires ?? []).find((need) => LACKING.includes(need));

        test(entry.name, { skip: lacking ? `needs ${lacking}` : false }, () =>
          play(machine, shell, entry),
        );
      }
    });
  }
}
