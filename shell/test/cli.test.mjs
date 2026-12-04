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

/** A stand-in for the API: answers with `answer(request, index)`, 200 and RESULT by default. */
let answer;
const requests = [];
const http = createServer((request, response) => {
  const chunks = [];

  request.on("data", (chunk) => chunks.push(chunk));
  request.on("end", () => {
    const seen = {
      path: request.url,
      headers: request.headers,
      text: JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}").text,
    };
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

    test("the key is never among curl's arguments", async () => {
      // A curl of our own in front of the real one, writing down what it was given.
      const ran = await run(["hello"], {
        env: { DETOXIFY_API_KEY: KEY },
        before: [
          "real=$(command -v curl)",
          "mkdir -p bin",
          `printf '#!/bin/sh\\nprintf "%%s\\\\n" "$@" >> "%s/curl-arguments"\\nexec "%s" "$@"\\n' "$PWD" "$real" > bin/curl`,
          "chmod +x bin/curl",
          'PATH="$PWD/bin:$PATH"; export PATH',
        ].join("\n"),
      });

      assert.equal(ran.status, 0, ran.stderr);
      assert.equal(requests[0].headers.authorization, `Bearer ${KEY}`);
      const seen = (await machine.shell(`cat ${quote(`${machine.dir}/curl-arguments`)}`)).stdout;

      assert.match(seen, /v1\/analyze/);
      assert.ok(!seen.includes(KEY), seen);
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
