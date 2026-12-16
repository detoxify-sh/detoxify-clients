/**
 * What the shared conformance cases do not cover: the command line itself. Options and the
 * environment variables behind them, the ways a text is given, what is printed, the exit
 * status, and the cache on disk.
 *
 * Runs here and on each machine in DETOXIFY_TEST_HOSTS (see support.mjs), under each
 * machine's `sh`.
 */
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { after, beforeEach, describe, test } from "node:test";

import { quote, startMachines } from "./support.mjs";

const SCORES = {
  toxicity: 0.91,
  severe_toxicity: 0.0001,
  obscene: 0.0002,
  threat: 0.00014,
  insult: 0.72,
  identity_attack: 0.00014,
};
const RESULT = { model: "original", scores: SCORES };
const KEY = "dtx_cli_test_0123456789abcdef";
const PUBLISHABLE = "dtxp_cli_test_0123456789abcdef";
const MINTED = {
  id: "pk_cli0001",
  publishable_key: PUBLISHABLE,
  expires_at: "2030-01-01T00:10:00.000Z",
  allowed_origins: null,
  device_key: null,
  max_units: null,
  label: null,
};

/** A stand-in for the API: answers with `answer(request, index)`, 200 and RESULT by default. */
let answer;
const requests = [];
const http = createServer((request, response) => {
  const chunks = [];

  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const sent = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
    const seen = { path: request.url, headers: request.headers, text: sent.text, body: sent };
    const index = requests.push(seen) - 1;
    const { status = 200, headers = {}, body = RESULT, delayMs = 0 } = answer?.(seen, index) ?? {};

    setTimeout(() => {
      response.writeHead(status, { "content-type": "application/json", ...headers });
      response.end(typeof body === "string" ? body : JSON.stringify(body));
    }, delayMs);
  });
});

await new Promise((resolve) => http.listen(0, "127.0.0.1", resolve));
const machines = await startMachines(`http://127.0.0.1:${http.address().port}`);

after(async () => {
  for (const machine of machines) await machine.stop();
  http.closeAllConnections();
  await new Promise((resolve) => http.close(resolve));
});

beforeEach(() => {
  answer = undefined;
  requests.length = 0;
});

const overloaded = () => ({
  status: 503,
  body: { error: { code: "overloaded", message: "Busy." } },
});
const DEAD = "http://127.0.0.1:1";
const expired = () => ({
  status: 401,
  body: { error: { code: "publishable_key_expired", message: "Expired." } },
});
/** A key command that prints `key` and adds a line to `key-runs` each time it runs. */
const printing = (key) => `echo run >> key-runs; echo ${key}`;

for (const machine of machines) {
  const shell = machine.shells[0];
  /** Runs the script against the stand-in unless the arguments or environment say otherwise. */
  const run = (args, options = {}) =>
    machine.run(shell, {
      ...options,
      args,
      env: { DETOXIFY_BASE_URL: machine.url, ...options.env },
    });

  describe(`${machine.name}: ${shell}`, () => {
    describe("an option overrides its environment variable, which overrides the default", () => {
      test("the address", async () => {
        const fromEnv = await run(["hello"]);

        assert.equal(fromEnv.status, 0, fromEnv.stderr);
        assert.equal(requests.length, 1);
        assert.equal(requests[0].path, "/v1/analyze");

        const fromOption = await run(["--base-url", `${machine.url}/`, "--retries", "0", "hello"], {
          env: { DETOXIFY_BASE_URL: DEAD },
        });

        assert.equal(fromOption.status, 0, fromOption.stderr);
        assert.equal(requests.length, 2);

        const dead = await run(["--retries", "0", "hello"], { env: { DETOXIFY_BASE_URL: DEAD } });

        assert.equal(dead.status, 17);
      });

      test("the key", async () => {
        await run(["hello"]);
        await run(["one"], { env: { DETOXIFY_API_KEY: KEY } });
        await run(["-k", "dtx_other", "two"], { env: { DETOXIFY_API_KEY: KEY } });
        await run(["--api-key=", "three"], { env: { DETOXIFY_API_KEY: KEY } });

        assert.deepEqual(
          requests.map((request) => request.headers.authorization),
          [undefined, `Bearer ${KEY}`, "Bearer dtx_other", undefined],
        );
      });

      test("the mode and the publishable key", async () => {
        const env = { DETOXIFY_MODE: "client", DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE };

        await run(["one"], { env });
        await run(["--publishable-key", "dtxp_other", "two"], { env });
        await run(["--publishable-key=", "three"], { env });
        await run(["--mode", "server", "four"], { env: { DETOXIFY_MODE: "client" } });
        // Client mode does not read the API key's variable.
        await run(["--mode=client", "five"], { env: { DETOXIFY_API_KEY: KEY } });

        assert.deepEqual(
          requests.map((request) => request.headers.authorization),
          [`Bearer ${PUBLISHABLE}`, "Bearer dtxp_other", undefined, undefined, undefined],
        );
        assert.equal((await run(["--mode", "sideways", "x"])).status, 2);
        assert.equal((await run(["x"], { env: { DETOXIFY_MODE: "browser" } })).status, 2);
      });

      test("a publishable key, or a command that prints one, means client mode", async () => {
        // The API key's variable is then not read.
        const env = { DETOXIFY_API_KEY: KEY };

        await run(["--publishable-key", PUBLISHABLE, "one"], { env });
        await run(["two"], { env: { ...env, DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE } });
        await run(["--publishable-key-command", "echo dtxp_printed", "three"], { env });
        await run(["four"], {
          env: { ...env, DETOXIFY_PUBLISHABLE_KEY_COMMAND: "echo dtxp_printed" },
        });
        // With neither, it is server mode as before.
        await run(["five"], { env });

        assert.deepEqual(
          requests.map((request) => request.headers.authorization),
          [
            `Bearer ${PUBLISHABLE}`,
            `Bearer ${PUBLISHABLE}`,
            "Bearer dtxp_printed",
            "Bearer dtxp_printed",
            `Bearer ${KEY}`,
          ],
        );
      });

      test("the key command, and which wins of it and a key", async () => {
        const env = {
          DETOXIFY_MODE: "client",
          DETOXIFY_PUBLISHABLE_KEY_COMMAND: "echo dtxp_from_variable",
        };

        await run(["one"], { env });
        await run(["--publishable-key-command", "echo dtxp_from_option", "two"], { env });
        // An option overrides the other setting's variable too.
        await run(["--publishable-key", "dtxp_given", "three"], { env });
        await run(["--publishable-key-command", "echo dtxp_from_option", "four"], {
          env: { DETOXIFY_MODE: "client", DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE },
        });

        assert.deepEqual(
          requests.map((request) => request.headers.authorization),
          [
            "Bearer dtxp_from_variable",
            "Bearer dtxp_from_option",
            "Bearer dtxp_given",
            "Bearer dtxp_from_option",
          ],
        );

        // Given at the same level, nothing says which was meant.
        const both = await run(
          ["--publishable-key", "dtxp_given", "--publishable-key-command", "echo dtxp_x", "x"],
          { env: { DETOXIFY_MODE: "client" } },
        );

        assert.equal(both.status, 2);
        assert.equal(
          (await run(["x"], { env: { ...env, DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE } })).status,
          2,
        );
        assert.equal(requests.length, 4);
      });

      test("the format", async () => {
        const table = await run(["hello"], { env: { DETOXIFY_FORMAT: "table" } });

        assert.match(table.stdout, /^toxicity +0\.91$/m);
        const json = await run(["--json", "hello"], { env: { DETOXIFY_FORMAT: "table" } });

        assert.deepEqual(JSON.parse(json.stdout), RESULT);
        const asked = await run(["--format", "table", "hello"]);

        assert.match(asked.stdout, /^identity_attack +0\.00014$/m);
      });

      test("the threshold", async () => {
        assert.equal((await run(["hello"])).status, 0);
        assert.equal((await run(["hello"], { env: { DETOXIFY_THRESHOLD: "0.9" } })).status, 1);
        assert.equal(
          (await run(["-t", "0.95", "hello"], { env: { DETOXIFY_THRESHOLD: "0.9" } })).status,
          0,
        );
        // At the threshold counts as reaching it.
        assert.equal((await run(["--threshold", "0.91", "hello"])).status, 1);
      });

      test("the retries", async () => {
        answer = overloaded;
        const byDefault = await run(["hello"]);

        assert.equal(byDefault.status, 16);
        assert.equal(requests.length, 3);

        requests.length = 0;
        await run(["hello"], { env: { DETOXIFY_MAX_RETRIES: "0" } });
        assert.equal(requests.length, 1);

        requests.length = 0;
        await run(["--retries", "1", "hello"], { env: { DETOXIFY_MAX_RETRIES: "0" } });
        assert.equal(requests.length, 2);
      });

      test("the timeout", async () => {
        answer = () => ({ delayMs: 1500 });
        const slow = await run(["--retries", "0", "hello"], { env: { DETOXIFY_TIMEOUT: "0.3" } });

        assert.equal(slow.status, 17);
        assert.match(slow.stderr, /did not answer within 0\.3 seconds/);

        const patient = await run(["--retries", "0", "--timeout", "20", "hello"], {
          env: { DETOXIFY_TIMEOUT: "0.3" },
        });

        assert.equal(patient.status, 0, patient.stderr);
      });

      test("splitting", async () => {
        const long = "word ".repeat(5000);

        await run([], { stdin: long });
        assert.equal(requests.length, 2);

        requests.length = 0;
        await run([], { stdin: long, env: { DETOXIFY_SPLIT: "0" } });
        assert.equal(requests.length, 1);

        requests.length = 0;
        await run(["--split"], { stdin: long, env: { DETOXIFY_SPLIT: "0" } });
        assert.equal(requests.length, 2);

        requests.length = 0;
        await run(["--no-split"], { stdin: long });
        assert.equal(requests.length, 1);
      });

      test("the cache, its directory and its size", async () => {
        const count = async (dir) =>
          Number(
            (await machine.shell(`ls ${quote(`${machine.dir}/${dir}`)} 2>/dev/null | wc -l`))
              .stdout,
          );

        await run(["hello"], { env: { DETOXIFY_CACHE: "0", DETOXIFY_CACHE_DIR: "off" } });
        assert.equal(await count("off"), 0);

        await run(["--cache", "hello"], { env: { DETOXIFY_CACHE: "0", DETOXIFY_CACHE_DIR: "on" } });
        assert.equal(await count("on"), 1);

        await run(["--no-cache", "hello"], { env: { DETOXIFY_CACHE_DIR: "refused" } });
        assert.equal(await count("refused"), 0);

        await run(["--cache-dir", "chosen", "hello"], {
          env: { DETOXIFY_CACHE_DIR: "passed-over" },
        });
        assert.equal(await count("chosen"), 1);
        assert.equal(await count("passed-over"), 0);

        await run(["hello"], { env: { DETOXIFY_CACHE_SIZE: "0", DETOXIFY_CACHE_DIR: "none" } });
        assert.equal(await count("none"), 0);

        await run(["--cache-size", "5", "hello"], {
          env: { DETOXIFY_CACHE_SIZE: "0", DETOXIFY_CACHE_DIR: "some" },
        });
        assert.equal(await count("some"), 1);

        // With neither, it is under the user's own cache directory.
        await run(["hello"], { env: { XDG_CACHE_HOME: "xdg", DETOXIFY_CACHE_DIR: "" } });
        assert.equal(await count("xdg/detoxify.sh"), 1);
      });
    });

    test("a setting that cannot be used is refused, naming where it came from", async () => {
      for (const [args, env, named] of [
        [["--timeout", "soon", "x"], {}, "--timeout"],
        [["x"], { DETOXIFY_TIMEOUT: "0" }, "DETOXIFY_TIMEOUT"],
        [["--retries", "-1", "x"], {}, "--retries"],
        [["x"], { DETOXIFY_MAX_RETRIES: "many" }, "DETOXIFY_MAX_RETRIES"],
        [["--threshold", "2", "x"], {}, "--threshold"],
        [["x"], { DETOXIFY_FORMAT: "xml" }, "DETOXIFY_FORMAT"],
        [["x"], { DETOXIFY_CACHE: "maybe" }, "DETOXIFY_CACHE"],
        [["--base-url", "api.example.test", "x"], {}, "--base-url"],
        [["--colour", "x"], {}, "--colour"],
        [["--json=yes", "x"], {}, "--json"],
        [["x", "--timeout"], {}, "--timeout"],
        [["-f", "no-such-file"], {}, "no-such-file"],
        [["--label", "a session", "x"], {}, "--create-publishable-key"],
        [["--allowed-origin", "https://app.example.com", "x"], {}, "--create-publishable-key"],
        [["--create-publishable-key", "x"], { DETOXIFY_API_KEY: KEY }, "takes no text"],
        [["--create-publishable-key", "--expires-in", "soon"], {}, "--expires-in"],
        [["--create-publishable-key", "--max-units", "010"], {}, "--max-units"],
        [["--create-publishable-key=now"], {}, "--create-publishable-key"],
        [["--publishable-key", "dtxp_a\nb", "x"], { DETOXIFY_MODE: "client" }, "line break"],
      ]) {
        const ran = await run(args, { env });

        assert.equal(ran.status, 2, `${args} ${JSON.stringify(env)}`);
        assert.ok(ran.stderr.includes(named), ran.stderr);
        assert.equal(ran.stdout, "");
      }
      assert.equal(requests.length, 0);
    });

    test("the text is the arguments, a file, or standard input", async () => {
      await run(["two", "words"]);
      await run(["--", "--not-an-option"]);
      await run(["-f", "comment.txt"], { before: "printf 'from a file\\n' > comment.txt" });
      await run([], { stdin: "piped in\nover two lines" });
      await run(["-"], { stdin: "by a dash" });
      await run(["--file=-"], { stdin: 'tab\there \u0001 café 😀 "q" \\' });

      assert.deepEqual(
        requests.map((request) => request.text),
        [
          "two words",
          "--not-an-option",
          "from a file\n",
          "piped in\nover two lines",
          "by a dash",
          'tab\there \u0001 café 😀 "q" \\',
        ],
      );
    });

    test("--help and --version need nothing else", async () => {
      const help = await machine.run(shell, { args: ["--help"] });

      assert.equal(help.status, 0);
      assert.match(help.stdout, /DETOXIFY_API_KEY/);
      const version = await machine.run(shell, { args: ["-V"] });

      assert.match(version.stdout, /^detoxify\.sh \d+\.\d+\.\d+/);
    });

    test("--quiet prints nothing and keeps the exit status", async () => {
      const calm = await run(["-q", "-t", "0.95", "hello"]);

      assert.deepEqual([calm.status, calm.stdout, calm.stderr], [0, "", ""]);
      const toxic = await run(["--quiet", "--threshold=0.5", "hello"]);

      assert.deepEqual([toxic.status, toxic.stdout, toxic.stderr], [1, "", ""]);
    });

    test("a long text: the highest of each score, or every segment's", async () => {
      const second = { ...SCORES, toxicity: 0.05, threat: 0.4 };
      const long = "word ".repeat(5000);

      answer = (_, index) => ({ body: { model: "original", scores: index ? second : SCORES } });
      const highest = await run(["--no-cache"], { stdin: long });

      assert.deepEqual(JSON.parse(highest.stdout), {
        model: "original",
        scores: { ...SCORES, threat: 0.4 },
      });

      requests.length = 0;
      const each = await run(["--no-cache", "--segments"], { stdin: long });

      assert.deepEqual(JSON.parse(each.stdout), [RESULT, { model: "original", scores: second }]);

      requests.length = 0;
      const table = await run(["--no-cache", "--segments", "--table"], { stdin: long });

      assert.match(table.stdout, /^segment 1 of 2\ntoxicity +0\.91\n/);
      assert.match(table.stdout, /\n\nsegment 2 of 2\ntoxicity +0\.05\n/);
    });

    test("an error for reading: the message, its details, where to go and when to retry", async () => {
      answer = () => ({
        status: 429,
        headers: { "retry-after": "30" },
        body: `{"error":{"code":"quota_exceeded","message":"Caf\\u00e9 \\ud83d\\ude00 is\\nfull.","help_url":"https://www.example.test/pricing","details":[{"path":"text","message":"too \\"long\\""},"skipped"]}}`,
      });
      const ran = await run(["--table", "hello"]);

      assert.equal(ran.status, 13);
      assert.equal(ran.stdout, "");
      assert.equal(
        ran.stderr,
        [
          "detoxify.sh: Café 😀 is full. (quota_exceeded, HTTP 429)",
          '  text: too "long"',
          "  More at https://www.example.test/pricing",
          "  Try again in 30 seconds.",
          "",
        ].join("\n"),
      );
    });

    test("Retry-After as a date", async () => {
      answer = (_, index) =>
        index
          ? {}
          : { ...overloaded(), headers: { "retry-after": "Fri, 31 Dec 2099 23:59:59 GMT" } };
      const far = await run(["hello"]);

      // Capped, however far off.
      assert.deepEqual(far.waits, [60]);

      requests.length = 0;
      answer = (_, index) =>
        index
          ? {}
          : { ...overloaded(), headers: { "retry-after": "Sunday, 06-Nov-94 08:49:37 GMT" } };
      const past = await run(["hello two"]);

      assert.deepEqual(past.waits, [0]);

      requests.length = 0;
      answer = (_, index) =>
        index ? {} : { ...overloaded(), headers: { "retry-after": "sometime" } };
      const unreadable = await run(["hello three"]);

      assert.equal(unreadable.waits.length, 1);
      assert.ok(unreadable.waits[0] >= 0.25 && unreadable.waits[0] <= 0.75);
    });

    test("no key is ever among curl's arguments", async () => {
      // A curl of our own in front of the real one, writing down what it was given.
      const before = [
        "real=$(command -v curl)",
        "mkdir -p bin",
        `printf '#!/bin/sh\\nprintf "%%s\\\\n" "$@" >> "%s/curl-arguments"\\nexec "%s" "$@"\\n' "$PWD" "$real" > bin/curl`,
        "chmod +x bin/curl",
        'PATH="$PWD/bin:$PATH"; export PATH',
      ].join("\n");
      const client = { DETOXIFY_MODE: "client" };

      answer = (seen) => (seen.path === "/v1/publishable-keys" ? { body: MINTED } : {});
      // An API key, when analyzing and when minting; a publishable key, given and fetched.
      for (const [args, env, key] of [
        [["hello"], { DETOXIFY_API_KEY: KEY }, KEY],
        [["--create-publishable-key"], { DETOXIFY_API_KEY: KEY }, KEY],
        [["hello"], { ...client, DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE }, PUBLISHABLE],
        [["--publishable-key-command", `echo ${PUBLISHABLE}`, "hello"], client, PUBLISHABLE],
      ]) {
        requests.length = 0;
        await machine.shell(`rm -f ${quote(`${machine.dir}/curl-arguments`)}`);
        const ran = await run(args, { env, before });

        assert.equal(ran.status, 0, ran.stderr);
        assert.equal(requests[0].headers.authorization, `Bearer ${key}`);
        const seen = (await machine.shell(`cat ${quote(`${machine.dir}/curl-arguments`)}`)).stdout;

        assert.match(seen, /\/v1\//);
        assert.ok(!seen.includes(key), seen);
      }
    });

    describe("a setting that would expose or misplace a key", () => {
      test("is refused as invalid_configuration, without the key, before anything is sent", async () => {
        const client = { DETOXIFY_MODE: "client" };
        const server = { DETOXIFY_MODE: "server" };

        for (const [args, env] of [
          [["-k", KEY, "x"], client],
          [["-k", "not-even-a-key", "x"], client],
          [["--publishable-key", KEY, "x"], client],
          [["x"], { ...client, DETOXIFY_PUBLISHABLE_KEY: KEY }],
          [["--publishable-key-command", `echo ${KEY}`, "x"], client],
          [["--publishable-key-command", "true", "x"], client],
          [["--publishable-key-command", "echo dtxp_one; echo dtxp_two", "x"], client],
          [["--create-publishable-key"], { ...client, DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE }],
          [["-k", PUBLISHABLE, "x"], {}],
          [["x"], { DETOXIFY_API_KEY: PUBLISHABLE }],
          // Told it is on a server, it refuses a publishable key however it is given.
          [["--mode", "server", "--publishable-key", PUBLISHABLE, "x"], {}],
          [["--mode", "server", "x"], { ...client, DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE }],
          [["x"], { ...server, DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE }],
          [["x"], { ...server, DETOXIFY_PUBLISHABLE_KEY_COMMAND: `echo ${PUBLISHABLE}` }],
          // Not told, a publishable key makes it client mode, which refuses an API key
          // and cannot mint.
          [["-k", KEY, "--publishable-key", PUBLISHABLE, "x"], {}],
          [["-k", KEY, "x"], { DETOXIFY_PUBLISHABLE_KEY_COMMAND: `echo ${PUBLISHABLE}` }],
          [["--create-publishable-key"], { DETOXIFY_PUBLISHABLE_KEY: PUBLISHABLE }],
          [["--create-publishable-key"], {}],
        ]) {
          const ran = await run(args, { env });
          const said = `${args} ${JSON.stringify(env)}: ${ran.stderr}`;

          assert.equal(ran.status, 10, said);
          assert.equal(ran.stdout, "");
          const { error } = JSON.parse(ran.stderr);

          assert.deepEqual(
            [error.kind, error.code, error.status],
            ["Detoxify", "invalid_configuration", null],
            said,
          );
          assert.ok(!ran.stderr.includes(KEY) && !ran.stderr.includes(PUBLISHABLE), said);
        }
        assert.equal(requests.length, 0);
      });

      test("for reading, with --table", async () => {
        const ran = await run(["--table", "--mode", "client", "-k", KEY, "x"]);

        assert.equal(ran.status, 10);
        assert.match(
          ran.stderr,
          /^detoxify\.sh: An API key must not .* \(invalid_configuration\)\n$/,
        );
      });
    });

    describe("the key command", () => {
      const client = { DETOXIFY_MODE: "client" };
      const runs = async () =>
        Number(
          (await machine.shell(`grep -c run ${quote(`${machine.dir}/key-runs`)} 2>/dev/null`))
            .stdout,
        );
      const fresh = "rm -f key-runs";

      test("runs once for a text sent in parts, and not at all for one in the cache", async () => {
        const env = { ...client, DETOXIFY_CACHE_DIR: "fetched" };
        const args = ["--publishable-key-command", printing(PUBLISHABLE)];

        await run(args, { env, stdin: "word ".repeat(5000), before: fresh });
        assert.equal(requests.length, 2);
        assert.equal(await runs(), 1);

        await run(args, { env, stdin: "word ".repeat(5000), before: fresh });
        assert.equal(requests.length, 2);
        assert.equal(await runs(), 0);
      });

      test("runs again when the key has expired, once for each part of the text", async () => {
        // Each part's first request is refused as expired, and its second served.
        answer = (_, index) => (index % 2 ? {} : expired());
        const ran = await run(
          [
            "--no-cache",
            "--publishable-key-command",
            'echo run >> key-runs; echo "dtxp_$(grep -c run key-runs)"',
          ],
          { env: client, stdin: "word ".repeat(5000), before: fresh },
        );

        assert.equal(ran.status, 0, ran.stderr);
        assert.deepEqual(ran.waits, []);
        assert.deepEqual(
          requests.map((request) => request.headers.authorization),
          ["Bearer dtxp_1", "Bearer dtxp_2", "Bearer dtxp_2", "Bearer dtxp_3"],
        );
      });

      test("has nothing on its standard input, and a carriage return is not part of the key", async () => {
        const ran = await run(["--publishable-key-command", `cat; printf '${PUBLISHABLE}\\r\\n'`], {
          env: client,
          stdin: "the text",
        });

        assert.equal(ran.status, 0, ran.stderr);
        assert.equal(requests[0].headers.authorization, `Bearer ${PUBLISHABLE}`);
        assert.equal(requests[0].text, "the text");
      });

      test("its failure is the run's, with its status and its words", async () => {
        const command = "echo 'no session' >&2; echo 'sign in first' >&2; exit 7";
        const ran = await run(["--publishable-key-command", command, "x"], { env: client });

        assert.equal(ran.status, 19);
        assert.equal(ran.stdout, "");
        assert.deepEqual(JSON.parse(ran.stderr), {
          error: {
            kind: "KeyCommand",
            code: null,
            status: null,
            message: "The publishable key command failed with status 7: no session sign in first",
            help_url: null,
            retry_after: null,
            details: null,
          },
        });

        const table = await run(["--table", "x"], {
          env: {
            ...client,
            DETOXIFY_PUBLISHABLE_KEY_COMMAND: 'echo "a \\"quoted\\" \\\\ word" >&2; exit 3',
          },
        });

        assert.equal(table.status, 19);
        assert.equal(
          table.stderr,
          'detoxify.sh: The publishable key command failed with status 3: a "quoted" \\ word\n',
        );
        assert.equal(requests.length, 0);
      });

      test("what it says on standard error is not shown when it succeeds", async () => {
        const ran = await run(
          ["--publishable-key-command", `echo fetching >&2; echo ${PUBLISHABLE}`, "x"],
          { env: client },
        );

        assert.deepEqual([ran.status, ran.stderr], [0, ""]);
      });
    });

    describe("minting a publishable key", () => {
      const env = { DETOXIFY_API_KEY: KEY };

      test("sends only the locks asked for, each written as JSON", async () => {
        const label = 'tab\there "q" \\ café 😀\nsecond line \u0001';
        const origins = ["https://app.example.com", 'https://"odd".example.com'];

        answer = () => ({ body: MINTED });
        await run(["--create-publishable-key"], { env });
        await run(
          [
            "--create-publishable-key",
            "--expires-in=600",
            "--allowed-origin",
            origins[0],
            `--allowed-origin=${origins[1]}`,
            "--device-key",
            "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I",
            "--max-units",
            "200",
            "--label",
            label,
          ],
          { env },
        );
        await run(["--create-publishable-key", "--label", "", "--max-units", "0"], { env });

        assert.deepEqual(
          requests.map((request) => [request.path, request.headers.authorization]),
          Array.from({ length: 3 }, () => ["/v1/publishable-keys", `Bearer ${KEY}`]),
        );
        assert.deepEqual(
          requests.map((request) => request.body),
          [
            {},
            {
              expires_in: 600,
              allowed_origins: origins,
              device_key: "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I",
              max_units: 200,
              label,
            },
            { max_units: 0, label: "" },
          ],
        );
      });

      test("prints the key as JSON, or for reading, or not at all", async () => {
        const full = {
          ...MINTED,
          allowed_origins: ["https://app.example.com", "https://*.example.com"],
          device_key: "0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I",
          max_units: 200,
          label: 'caf\u00e9 "42"',
        };

        answer = () => ({ body: { ...full, more: "than this script knows" } });
        const json = await run(["--create-publishable-key"], { env });

        assert.equal(json.status, 0, json.stderr);
        assert.deepEqual(JSON.parse(json.stdout), {
          id: full.id,
          key: PUBLISHABLE,
          expires_at: full.expires_at,
          allowed_origins: full.allowed_origins,
          device_key: full.device_key,
          max_units: 200,
          label: full.label,
        });

        const table = await run(["--create-publishable-key", "--table"], { env });

        assert.equal(
          table.stdout,
          [
            "id               pk_cli0001",
            `key              ${PUBLISHABLE}`,
            "expires_at       2030-01-01T00:10:00.000Z",
            "allowed_origins  https://app.example.com https://*.example.com",
            "device_key       0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I",
            "max_units        200",
            'label            café "42"',
            "",
          ].join("\n"),
        );

        answer = () => ({ body: MINTED });
        const bare = await run(["--create-publishable-key", "--table"], { env });

        assert.match(bare.stdout, /^allowed_origins +-\ndevice_key +-\nmax_units +-\nlabel +-$/m);

        const quiet = await run(["--create-publishable-key", "--quiet"], { env });

        assert.deepEqual([quiet.status, quiet.stdout, quiet.stderr], [0, "", ""]);
      });

      test("is never kept: every mint is a request", async () => {
        const kept = { ...env, DETOXIFY_CACHE_DIR: "minted" };

        answer = () => ({ body: MINTED });
        await run(["--create-publishable-key"], { env: kept });
        await run(["--create-publishable-key"], { env: kept });

        assert.equal(requests.length, 2);
        const files = await machine.shell(`ls ${quote(`${machine.dir}/minted`)} 2>/dev/null`);

        assert.equal(files.stdout, "");
      });

      test("does not wait for a text on standard input", async () => {
        answer = () => ({ body: MINTED });
        const ran = await run(["--create-publishable-key"], { env, stdin: "not a text" });

        assert.equal(ran.status, 0, ran.stderr);
        assert.deepEqual(requests[0].body, {});
      });
    });

    describe("the cache", () => {
      const inDir = (dir, command) =>
        machine.shell(`cd ${quote(`${machine.dir}/${dir}`)} && ${command}`);

      test("a text already scored is not sent again, and the text is not kept", async () => {
        const env = { DETOXIFY_CACHE_DIR: "kept" };
        const first = await run(["a secret remark"], { env });
        const again = await run(["--table", "a secret remark"], { env });

        assert.equal(requests.length, 1);
        assert.deepEqual(JSON.parse(first.stdout), RESULT);
        assert.match(again.stdout, /^toxicity +0\.91$/m);

        const files = (await inDir("kept", "ls -A && cat ./*")).stdout;

        assert.match(files, /^[0-9a-f]{64}\n\d+\n\{"model":"original"/);
        assert.ok(!files.includes("secret"));

        // Another text, and the same text at another address, are fetched.
        await run(["another remark"], { env });
        await run(["--base-url", `${machine.url}/elsewhere`, "a secret remark"], { env });
        assert.equal(requests.length, 3);
      });

      test("an error is not kept", async () => {
        const env = { DETOXIFY_CACHE_DIR: "errors" };

        answer = (_, index) =>
          index
            ? {}
            : { status: 400, body: { error: { code: "invalid_request", message: "No." } } };
        assert.equal((await run(["hello"], { env })).status, 11);
        assert.equal((await run(["hello"], { env })).status, 0);
        assert.equal(requests.length, 2);
      });

      test("a result is used for six hours from when it was fetched", async () => {
        const env = { DETOXIFY_CACHE_DIR: "aged" };
        const age = (seconds) =>
          inDir(
            "aged",
            `for f in *; do { echo $(( $(date +%s) - ${seconds} )); sed 1d "$f"; } > new && mv new "$f"; done`,
          );

        await run(["hello"], { env });
        await age(6 * 3600 - 120);
        await run(["hello"], { env });
        assert.equal(requests.length, 1);

        // Being read did not make it any younger.
        await age(6 * 3600 + 5);
        await run(["hello"], { env });
        assert.equal(requests.length, 2);
        await run(["hello"], { env });
        assert.equal(requests.length, 2);
      });

      test("an entry that cannot be read is fetched again", async () => {
        const env = { DETOXIFY_CACHE_DIR: "damaged" };

        await run(["hello"], { env });
        await inDir("damaged", 'for f in *; do echo "not a result" > "$f"; done');
        const ran = await run(["hello"], { env });

        assert.deepEqual(JSON.parse(ran.stdout), RESULT);
        assert.equal(requests.length, 2);
      });

      test("the least recently used go first, and --clear-cache empties it", async () => {
        const env = { DETOXIFY_CACHE_DIR: "small", DETOXIFY_CACHE_SIZE: "2" };
        // File times are whole seconds on some systems.
        const pause = () => new Promise((resolve) => setTimeout(resolve, 1100));

        await run(["first"], { env });
        await pause();
        await run(["second"], { env });
        await pause();
        await run(["first"], { env });
        await pause();
        await run(["third"], { env });
        assert.equal(requests.length, 3);
        assert.equal(Number((await inDir("small", "ls | wc -l")).stdout), 2);

        await run(["first"], { env });
        assert.equal(requests.length, 3);
        await run(["second"], { env });
        assert.equal(requests.length, 4);

        await inDir("small", "echo mine > note.txt");
        const cleared = await run(["--clear-cache"], { env });

        assert.equal(cleared.status, 0);
        assert.equal((await inDir("small", "ls")).stdout.trim(), "note.txt");
      });
    });
  });
}
