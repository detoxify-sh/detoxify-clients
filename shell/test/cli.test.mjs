/**
 * What the shared conformance cases do not cover: the command line itself. Options and the
 * environment variables behind them, the ways a text is given, what is printed, the exit
 * status, and the cache on disk.
 *
 * Runs here and on each machine in DETOXIFY_TEST_HOSTS (see support.mjs), under each
 * machine's `sh`.
 */
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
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
const RESULT = { model: "detoxify", scores: SCORES };
/** What a model with one score answers. */
const ONE = { model: "textdetox", scores: { toxicity: 0.9 } };
/** What a model with a seventh score answers. */
const SEVEN = { model: "unbiased", scores: { ...SCORES, sexual_explicit: 0.3 } };
const SCORE_NAMES = Object.keys(SEVEN.scores);
/** The cache format every client shares; the script's files follow its keys and values. */
const CACHE = JSON.parse(
  readFileSync(new URL("../../conformance/cache.json", import.meta.url), "utf8"),
);
/** The name of the file a result is kept in. No model named is the default model. */
const entryName = (baseUrl, text, model = "detoxify") =>
  `v4-${createHash("sha256").update(`${baseUrl}\n${model}\n${text}`).digest("hex")}`;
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
    const seen = {
      path: request.url,
      method: request.method,
      headers: request.headers,
      text: sent.text,
      body: sent,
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
/** Answers a request that names the one-score model as that model does. */
const byModel = (seen) => (seen.body.model === "textdetox" ? { body: ONE } : {});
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

      test("the model", async () => {
        const env = { DETOXIFY_MODEL: "textdetox" };

        await run(["--no-cache", "one"]);
        await run(["--no-cache", "two"], { env });
        await run(["--no-cache", "--model", "another", "three"], { env });
        await run(["--no-cache", "-m", 'odd "name" \\', "four"]);
        // An empty option names none, whatever the variable says.
        await run(["--no-cache", "--model=", "five"], { env });

        assert.deepEqual(
          requests.map((request) => request.body),
          [
            { text: "one" },
            { text: "two", model: "textdetox" },
            { text: "three", model: "another" },
            { text: "four", model: 'odd "name" \\' },
            { text: "five" },
          ],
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
        const long = "word ".repeat(3000);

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
        [["--model", "text\ndetox", "x"], {}, "--model"],
        [["x"], { DETOXIFY_MODEL: "text\ndetox" }, "DETOXIFY_MODEL"],
        [["x", "--model"], {}, "--model"],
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
      const long = "word ".repeat(3000);

      answer = (_, index) => ({ body: { model: "detoxify", scores: index ? second : SCORES } });
      const highest = await run(["--no-cache"], { stdin: long });

      assert.deepEqual(JSON.parse(highest.stdout), {
        model: "detoxify",
        scores: { ...SCORES, threat: 0.4 },
      });

      requests.length = 0;
      const each = await run(["--no-cache", "--segments"], { stdin: long });

      assert.deepEqual(JSON.parse(each.stdout), [RESULT, { model: "detoxify", scores: second }]);

      requests.length = 0;
      const table = await run(["--no-cache", "--segments", "--table"], { stdin: long });

      assert.match(table.stdout, /^segment 1 of 2\ntoxicity +0\.91\n/);
      assert.match(table.stdout, /\n\nsegment 2 of 2\ntoxicity +0\.05\n/);
    });

    test("a model with a seventh score has it in the JSON, the table, a threshold and the highest", async () => {
      answer = () => ({ body: SEVEN });
      const args = ["--no-cache", "--model", "unbiased"];
      const json = await run([...args, "hello"]);

      assert.equal(json.stdout, `${JSON.stringify(SEVEN)}\n`);
      const table = await run([...args, "--table", "hello"]);

      assert.match(table.stdout, /\nidentity_attack +0\.00014\nsexual_explicit  0\.3\n$/);
      // The default model may have it too, and is not asked for it.
      answer = () => ({ body: { model: "detoxify", scores: SEVEN.scores } });
      assert.deepEqual(
        JSON.parse((await run(["--no-cache", "hello"])).stdout).scores,
        SEVEN.scores,
      );

      const calm = { ...SCORES, toxicity: 0.1, insult: 0.1 };
      const parts = [
        { ...calm, sexual_explicit: 0.2 },
        { ...calm, sexual_explicit: 0.7 },
      ];

      requests.length = 0;
      answer = (_, index) => ({ body: { model: "unbiased", scores: parts[index] } });
      const long = await run(args, { stdin: "word ".repeat(500) });

      assert.deepEqual(
        requests.map((request) => request.text.length),
        [2000, 500],
      );
      assert.deepEqual(JSON.parse(long.stdout).scores, parts[1]);
      // Only the seventh score reaches this threshold.
      for (const [threshold, status] of [
        ["0.7", 1],
        ["0.71", 0],
      ]) {
        requests.length = 0;
        const ran = await run([...args, "-q", "-t", threshold], { stdin: "word ".repeat(500) });

        assert.equal(ran.status, status);
      }
    });

    describe("a model with one score", () => {
      test("prints the scores it has, as JSON and for reading", async () => {
        answer = byModel;
        const json = await run(["--no-cache", "--model", "textdetox", "hello"]);

        assert.equal(json.stdout, '{"model":"textdetox","scores":{"toxicity":0.9}}\n');
        const table = await run(["--no-cache", "--model", "textdetox", "--table", "hello"]);

        assert.equal(table.stdout, "toxicity         0.9\n");
        const each = await run(["--no-cache", "--model", "textdetox", "--segments", "hello"]);

        assert.deepEqual(JSON.parse(each.stdout), [ONE]);
      });

      test("reaches a threshold by the scores it has", async () => {
        answer = byModel;
        const args = ["--no-cache", "--quiet", "--model", "textdetox"];

        assert.equal((await run([...args, "-t", "0.9", "hello"])).status, 1);
        assert.equal((await run([...args, "-t", "0.95", "hello"])).status, 0);
        // A score that is not there reaches nothing, even a threshold of 0.
        answer = () => ({ body: { model: "textdetox", scores: { toxicity: 0 } } });
        assert.equal((await run([...args, "-t", "0", "hello"])).status, 1);
        answer = () => ({ body: { model: "textdetox", scores: { toxicity: 0, insult: null } } });
        assert.equal((await run([...args, "-t", "0.01", "hello"])).status, 0);
      });

      test("is split at its own limit, and a long text has the highest of the scores the first part has", async () => {
        const long = "word ".repeat(500);
        const parts = [
          { toxicity: 0.2, insult: 0.1 },
          { toxicity: 0.7, threat: 0.99 },
        ];

        answer = (_, index) => ({ body: { model: "a-later-model", scores: parts[index] } });
        const highest = await run(["--no-cache", "--model", "a-later-model"], {
          stdin: long,
          env: { DETOXIFY_MODEL: "textdetox" },
        });

        // A model unknown here takes what the default takes: one request.
        assert.equal(requests.length, 1);
        assert.deepEqual(JSON.parse(highest.stdout).scores, parts[0]);

        requests.length = 0;
        const split = await run(["--no-cache", "--table"], {
          stdin: long,
          env: { DETOXIFY_MODEL: "textdetox" },
        });

        assert.deepEqual(
          requests.map((request) => [request.body.model, request.text.length]),
          [
            ["textdetox", 1500],
            ["textdetox", 1000],
          ],
        );
        assert.equal(split.stdout, "toxicity         0.7\ninsult           0.1\n");

        requests.length = 0;
        const each = await run(["--no-cache", "--segments", "--table", "-m", "textdetox"], {
          stdin: long,
        });

        assert.equal(
          each.stdout,
          [
            "segment 1 of 2",
            "toxicity         0.2",
            "insult           0.1",
            "",
            "segment 2 of 2",
            "toxicity         0.7",
            "threat           0.99",
            "",
          ].join("\n"),
        );
      });

      test("without toxicity is not a result, whatever the model", async () => {
        for (const body of [
          { model: "textdetox", scores: { insult: 0.3 } },
          { model: "detoxify", scores: { insult: 0.3 } },
        ]) {
          answer = () => ({ body });
          const ran = await run(["--no-cache", "--model", "textdetox", "hello"]);

          assert.equal(ran.status, 10);
          assert.equal(JSON.parse(ran.stderr).error.code, "unexpected_response");
        }
      });

      test("the default model's answer with toxicity alone is a result", async () => {
        const body = { model: "detoxify", scores: { toxicity: 0.4 } };

        answer = () => ({ body });
        const ran = await run(["--no-cache", "hello"]);

        assert.equal(ran.status, 0, ran.stderr);
        assert.deepEqual(JSON.parse(ran.stdout), body);
        const table = await run(["--no-cache", "--table", "hello"]);

        assert.equal(table.stdout, "toxicity         0.4\n");
        // A score that is not there reaches nothing, even a threshold of 0.
        assert.equal((await run(["--no-cache", "-q", "-t", "0.5", "hello"])).status, 0);
        assert.equal((await run(["--no-cache", "-q", "-t", "0.4", "hello"])).status, 1);
      });

      test("refused for the plan is a permission error", async () => {
        answer = () => ({
          status: 403,
          body: {
            error: {
              code: "model_not_allowed",
              message: "Not on this plan.",
              help_url: "https://console.example.test/plan/",
            },
          },
        });
        const ran = await run(["--model", "textdetox", "hello"]);

        assert.equal(ran.status, 18);
        assert.equal(requests.length, 1);
        const { error } = JSON.parse(ran.stderr);

        assert.deepEqual(
          [error.kind, error.code, error.help_url],
          ["PermissionDenied", "model_not_allowed", "https://console.example.test/plan/"],
        );
      });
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

        await run(args, { env, stdin: "word ".repeat(3000), before: fresh });
        assert.equal(requests.length, 2);
        assert.equal(await runs(), 1);

        await run(args, { env, stdin: "word ".repeat(3000), before: fresh });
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
          { env: client, stdin: "word ".repeat(3000), before: fresh },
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

        assert.match(files, /^v4-[0-9a-f]{64}\n\d+\n\{"model":"detoxify"/);
        assert.ok(!files.includes("secret"));

        // Another text, and the same text at another address, are fetched.
        await run(["another remark"], { env });
        await run(["--base-url", `${machine.url}/elsewhere`, "a secret remark"], { env });
        assert.equal(requests.length, 3);
      });

      test("keeps each model's result for a text apart, and no model's with the default's", async () => {
        const env = { DETOXIFY_CACHE_DIR: "models" };

        answer = byModel;
        for (let round = 0; round < 2; round += 1) {
          const none = await run(["hi"], { env });
          const one = await run(["--model", "textdetox", "hi"], { env });
          const named = await run(["hi"], { env: { ...env, DETOXIFY_MODEL: "detoxify" } });

          assert.deepEqual(JSON.parse(none.stdout), RESULT);
          assert.deepEqual(JSON.parse(one.stdout), ONE);
          assert.deepEqual(JSON.parse(named.stdout), RESULT);
        }
        // A text that looks like a model and a text is still only a text.
        await run(["textdetox\nhi"], { env });

        assert.deepEqual(
          requests.map((request) => request.body),
          [{ text: "hi" }, { text: "hi", model: "textdetox" }, { text: "textdetox\nhi" }],
        );
        assert.deepEqual(
          (await inDir("models", "ls")).stdout.trim().split(/\r?\n/).sort(),
          [
            entryName(machine.url, "hi"),
            entryName(machine.url, "hi", "textdetox"),
            entryName(machine.url, "textdetox\nhi"),
          ].sort(),
        );

        // A named model's results count toward the size, and are cleared with the rest.
        await run(["--cache-size", "2", "--model", "textdetox", "more"], { env });
        assert.equal(Number((await inDir("models", "ls | wc -l")).stdout), 2);
        await run(["--clear-cache"], { env });
        assert.equal((await inDir("models", "ls")).stdout.trim(), "");
      });

      test("keeps a one-score result as the API's own JSON, under the model's name of file", async () => {
        const env = { DETOXIFY_CACHE_DIR: "one-score" };

        answer = () => ({ body: { model: "textdetox", scores: { more: 1, toxicity: 0.9 } } });
        await run(["--model", "textdetox", "hello"], { env });
        const again = await run(["--model", "textdetox", "hello"], { env });

        assert.equal(requests.length, 1);
        assert.deepEqual(JSON.parse(again.stdout), ONE);
        const files = (await inDir("one-score", "ls -A && sed 1d ./*")).stdout;

        assert.equal(
          files.replaceAll("\r", ""),
          `${entryName(machine.url, "hello", "textdetox")}\n${JSON.stringify(ONE)}\n`,
        );
      });

      test("does not read a result kept under an earlier format's name, and clears it", async () => {
        const env = { DETOXIFY_CACHE_DIR: "earlier-formats" };
        const hash = entryName(machine.url, "hello", "unbiased").replace(/^v4-/, "");
        // The names earlier versions gave: the digits alone (of the address and the text,
        // for no model), and after "v2-" or "v3-" for a model that was named.
        const earlier = [
          createHash("sha256").update(`${machine.url}\nhello`).digest("hex"),
          hash,
          `v2-${hash}`,
          `v3-${hash}`,
        ];
        const six = JSON.stringify({ model: "unbiased", scores: SCORES });

        answer = () => ({ body: SEVEN });
        await machine.shell(
          [
            `mkdir -p ${quote(`${machine.dir}/earlier-formats`)} && cd ${quote(`${machine.dir}/earlier-formats`)} || exit 1`,
            ...earlier.map((old) => `{ date +%s; printf '%s\\n' ${quote(six)}; } > ${quote(old)}`),
          ].join("\n"),
        );
        const ran = await run(["--model", "unbiased", "hello"], { env });

        assert.equal(requests.length, 1);
        assert.deepEqual(JSON.parse(ran.stdout), SEVEN);
        const plain = await run(["hello"], { env });

        assert.equal(requests.length, 2);
        assert.deepEqual(JSON.parse(plain.stdout), SEVEN);
        assert.equal(
          Number((await inDir("earlier-formats", "ls | wc -l")).stdout),
          earlier.length + 2,
        );
        await run(["--clear-cache"], { env });
        assert.equal((await inDir("earlier-formats", "ls")).stdout.trim(), "");
      });

      describe("the shared cache format", () => {
        // No request may leave for the addresses in the examples: a curl of our own stands
        // in front of the real one, and fails. A result then printed came from the file.
        const noCurl = [
          "mkdir -p no-curl",
          "printf '#!/bin/sh\\nexit 7\\n' > no-curl/curl",
          "chmod +x no-curl/curl",
          'PATH="$PWD/no-curl:$PATH"; export PATH',
        ].join("\n");
        /** Puts `value` in the cache as the result fetched just now for the entry `name`. */
        const keep = (dir, name, value) =>
          machine.shell(
            [
              `mkdir -p ${quote(`${machine.dir}/${dir}`)} && cd ${quote(`${machine.dir}/${dir}`)} || exit 1`,
              `{ date +%s; printf '%s\\n' ${quote(value)}; } > ${quote(name)}`,
            ].join("\n"),
          );
        const stored = JSON.stringify(RESULT);

        test("a file's name is the example key of its address, model and text", async () => {
          assert.equal(CACHE.keyPrefix, "detoxify:v4:");

          for (const [index, example] of CACHE.keys.entries()) {
            const { baseUrl, text, model, key } = example;
            // "v4-" in place of the prefix, which no file's name could hold on Windows.
            const name = `v4-${key.slice(CACHE.keyPrefix.length)}`;

            assert.equal(name, entryName(baseUrl, text, model));
            const dir = `example-${index}`;
            const args = ["--base-url", baseUrl, "--retries", "0"];

            if (model !== undefined) args.push("--model", model);
            const missed = await run([...args, "--", text], {
              env: { DETOXIFY_CACHE_DIR: dir },
              before: noCurl,
            });

            assert.equal(missed.status, 17, key);
            await keep(dir, name, stored);
            const found = await run([...args, "--", text], {
              env: { DETOXIFY_CACHE_DIR: dir },
              before: noCurl,
            });

            assert.equal(found.status, 0, `${key}: ${found.stderr}`);
            assert.deepEqual(JSON.parse(found.stdout), RESULT);
          }
          assert.equal(requests.length, 0);
        });

        test("reads every example value, with only the scores it has, in the API's order", async () => {
          for (const [index, { value, result }] of CACHE.values.entries()) {
            const dir = `value-${index}`;
            const model = result.model === "detoxify" ? undefined : result.model;
            const args = model === undefined ? ["hello"] : ["--model", model, "hello"];

            await keep(dir, entryName(machine.url, "hello", model), value);
            const ran = await run(args, { env: { DETOXIFY_CACHE_DIR: dir } });

            assert.equal(ran.status, 0, `${value}: ${ran.stderr}`);
            assert.deepEqual(JSON.parse(ran.stdout), result);
            assert.deepEqual(
              Object.keys(JSON.parse(ran.stdout).scores),
              SCORE_NAMES.filter((name) => name in result.scores),
            );
          }
          assert.equal(requests.length, 0);
        });

        test("an example that is not a value is a miss, and is replaced", async () => {
          for (const [index, value] of CACHE.invalidValues.entries()) {
            const dir = `invalid-${index}`;
            const name = entryName(machine.url, "hello");

            requests.length = 0;
            await keep(dir, name, value);
            const ran = await run(["hello"], { env: { DETOXIFY_CACHE_DIR: dir } });

            assert.equal(requests.length, 1, value);
            assert.deepEqual(JSON.parse(ran.stdout), RESULT);
            assert.equal(
              (await inDir(dir, `sed 1d ${name}`)).stdout.replaceAll("\r", ""),
              `${stored}\n`,
            );
          }
        });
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

    describe("asynchronous calls", () => {
      const ID = "a".repeat(64);
      const taken = (seen) => ({
        status: 202,
        body: { id: ID, status: "pending", environment: seen.body.environment },
      });
      const pending = { body: { id: ID, status: "pending" } };
      const completed = { body: { id: ID, status: "completed", result: RESULT } };
      const failed = {
        body: { id: ID, status: "failed", error: { code: "analysis_timeout", message: "Slow." } },
      };
      const inDir = (dir, command) =>
        machine.shell(`cd ${quote(`${machine.dir}/${dir}`)} && ${command}`);

      test("--environment hands the text over and prints where its result will be", async () => {
        answer = taken;
        const ran = await run(["-e", "production", "hello"], { env: { DETOXIFY_API_KEY: KEY } });

        assert.equal(ran.status, 0, ran.stderr);
        assert.deepEqual(JSON.parse(ran.stdout), {
          id: ID,
          status: "pending",
          environment: "production",
        });
        assert.deepEqual(requests[0].body, { text: "hello", environment: "production" });
        assert.equal(requests[0].headers.authorization, `Bearer ${KEY}`);

        const table = await run(["--environment=development", "--table", "hello"]);

        assert.match(table.stdout, /^id +a{64}$/m);
        assert.match(table.stdout, /^environment +development$/m);
      });

      test("a submission is never answered from the cache, and never kept in it", async () => {
        const env = { DETOXIFY_CACHE_DIR: "async-cache" };

        await run(["hello"], { env });
        answer = taken;
        await run(["--environment", "production", "hello"], { env });
        await run(["--environment", "production", "hello"], { env });
        answer = undefined;
        await run(["another"], { env });
        assert.deepEqual(
          requests.map((request) => [request.text, request.body.environment]),
          [
            ["hello", undefined],
            ["hello", "production"],
            ["hello", "production"],
            ["another", undefined],
          ],
        );
        // One entry for each text scored, and none for the text only handed over.
        assert.equal(Number((await inDir("async-cache", "ls | wc -l")).stdout), 2);
      });

      test("a long text is sent whole unless --split is given, whatever the variable says", async () => {
        const long = "This is a sentence. ".repeat(1250);

        answer = taken;
        const whole = await run(["--environment", "production"], {
          env: { DETOXIFY_SPLIT: "1" },
          stdin: long,
        });

        assert.equal(whole.status, 0, whole.stderr);
        assert.equal(requests.length, 1);
        assert.equal(requests[0].text, long);
        assert.equal(JSON.parse(whole.stdout).id, ID);

        const parts = await run(["--environment", "production", "--split"], { stdin: long });

        assert.equal(requests.length, 4);
        assert.equal(JSON.parse(parts.stdout).length, 3);
        assert.equal(
          requests
            .slice(1)
            .map((request) => request.text)
            .join(""),
          long,
        );
      });

      test("--result asks for a result with a GET, and prints it whatever its state", async () => {
        for (const [state, expected] of [
          [pending, { id: ID, status: "pending" }],
          [completed, { id: ID, status: "completed", result: RESULT }],
          [failed, failed.body],
        ]) {
          answer = () => state;
          const ran = await run(["--result", ID], { env: { DETOXIFY_API_KEY: KEY } });

          assert.equal(ran.status, 0, ran.stderr);
          assert.deepEqual(JSON.parse(ran.stdout), expected);
        }
        assert.deepEqual(
          requests.map((request) => [
            request.method,
            request.path,
            request.headers["content-type"],
          ]),
          Array.from({ length: 3 }, () => ["GET", `/v1/results/${ID}`, undefined]),
        );
      });

      test("--threshold counts against a completed result's scores, and nothing else", async () => {
        answer = () => completed;
        assert.equal((await run(["--result", ID, "-t", "0.9"])).status, 1);
        assert.equal((await run(["--result", ID, "-t", "0.95"])).status, 0);
        answer = () => pending;
        assert.equal((await run(["--result", ID, "-t", "0"])).status, 0);
        answer = () => failed;
        assert.equal((await run(["--result", ID, "-t", "0"])).status, 0);
      });

      test("a result prints as a table too", async () => {
        answer = () => completed;
        const ran = await run(["--result", ID, "--table"]);

        assert.match(ran.stdout, /^status +completed$/m);
        assert.match(ran.stdout, /^toxicity +0\.91$/m);

        answer = () => failed;
        assert.match(
          (await run(["--result", ID, "--table"])).stdout,
          /^error +analysis_timeout: Slow\.$/m,
        );
      });

      test("--wait asks until the result is there, for as long as it is told", async () => {
        answer = (_, index) => (index < 2 ? pending : completed);
        const ran = await run(["--result", ID, "--wait"]);

        assert.equal(ran.status, 0, ran.stderr);
        assert.equal(JSON.parse(ran.stdout).status, "completed");
        assert.deepEqual(ran.waits, [0.5, 1]);

        requests.length = 0;
        answer = () => pending;
        const gaveUp = await run(["--result", ID, "--wait=1"]);
        const { error } = JSON.parse(gaveUp.stderr);

        assert.equal(gaveUp.status, 10);
        assert.equal(error.code, "wait_timeout");
        assert.equal(error.status, null);
        assert.match(error.message, /after 0\.5 seconds/);
        assert.equal(requests.length, 2);
      });

      test("--environment with --wait hands the text over and prints its result", async () => {
        answer = (seen, index) =>
          seen.method === "POST" ? taken(seen) : index < 2 ? pending : completed;
        const ran = await run(["--environment", "production", "--wait", "hello"]);

        assert.equal(ran.status, 0, ran.stderr);
        assert.deepEqual(JSON.parse(ran.stdout), completed.body);
        assert.deepEqual(
          requests.map((request) => `${request.method} ${request.path}`),
          ["POST /v1/analyze", `GET /v1/results/${ID}`, `GET /v1/results/${ID}`],
        );
        assert.deepEqual(ran.waits, [0.5]);
      });

      test("is refused when the options do not go together, before anything is sent", async () => {
        for (const [args, said] of [
          [["--environment", "", "x"], "--environment"],
          [["--environment", "production", "--segments", "x"], "--split"],
          [["--environment", "production", "--result", ID], "do not go together"],
          [["--result", ID, "some text"], "no text"],
          [["--result", ""], "--result"],
          [["--wait", "hello"], "--wait"],
          [["--result", ID, "--wait=soon"], "--wait"],
          [["--environment", "production", "--split", "--wait", "x"], "--wait"],
          [["--webhook-id", "dlv_1", "x"], "--verify-webhook"],
          [["--verify-webhook", "--tolerance", "soon"], "--tolerance"],
          [["--verify-webhook", "the body"], "standard input"],
          [["--result-id", "--result", ID], "do not go together"],
        ]) {
          const ran = await run(args, { stdin: "" });

          assert.equal(ran.status, 2, `${args.join(" ")}: ${ran.stderr}`);
          assert.ok(ran.stderr.includes(said), `${args.join(" ")}: ${ran.stderr}`);
        }
        assert.equal(requests.length, 0);
      });

      test("client mode sends none of it", async () => {
        for (const args of [
          ["--environment", "production", "hello"],
          ["--result", ID],
          ["--result", ID, "--wait"],
        ]) {
          const ran = await run([...args, "--publishable-key", PUBLISHABLE]);

          assert.equal(ran.status, 10);
          assert.equal(JSON.parse(ran.stderr).error.code, "invalid_configuration");
        }
        assert.equal(requests.length, 0);
      });

      test("the help says how", async () => {
        const { stdout } = await run(["--help"]);

        for (const option of [
          "--environment",
          "--result",
          "--wait",
          "--result-id",
          "--verify-webhook",
        ]) {
          assert.ok(stdout.includes(option), option);
        }
      });
    });
  });
}
