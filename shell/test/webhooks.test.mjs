/**
 * What the script does with no request: the id a text's result has (`--result-id`) and
 * checking a webhook delivery (`--verify-webhook`). Every vector in
 * ../../conformance/webhooks.json, which every client is held to, is played here under
 * every shell found, and on each machine in DETOXIFY_TEST_HOSTS (see support.mjs).
 *
 * These are where the three platforms' tools differ most: the text is cleaned with tr and
 * sed, and a signature is two SHA-256 hashes over bytes that printf writes.
 */
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, describe, test } from "node:test";

import { startMachines } from "./support.mjs";

const VECTORS = JSON.parse(
  readFileSync(new URL("../../conformance/webhooks.json", import.meta.url), "utf8"),
);
// Nothing here calls the API, so the machines are given no server to reach.
const machines = await startMachines();

after(async () => {
  for (const machine of machines) await machine.stop();
});

/** A header's value, whatever the case of its name; undefined when it is not there. */
const header = (headers, name) =>
  Object.entries(headers).find(([given]) => given.toLowerCase() === name)?.[1];

/** A delivery's headers as the options that give them: one that is missing is not given. */
function deliveryOptions(vector) {
  const args = ["--verify-webhook"];

  for (const [name, option] of [
    ["webhook-id", "--webhook-id"],
    ["webhook-timestamp", "--webhook-timestamp"],
    ["webhook-signature", "--webhook-signature"],
  ]) {
    const value = header(vector.headers, name);

    if (value !== undefined) args.push(option, value);
  }
  if (vector.toleranceSeconds !== undefined)
    args.push("--tolerance", String(vector.toleranceSeconds));

  return args;
}

for (const machine of machines) {
  for (const shell of machine.shells) {
    describe(`${machine.name}: ${shell}`, () => {
      describe("--result-id", () => {
        for (const vector of VECTORS.resultIds) {
          test(vector.name, async () => {
            // On standard input, where any text can go; the model as its option.
            const ran = await machine.run(shell, {
              args: ["--result-id", ...(vector.model === null ? [] : ["--model", vector.model])],
              stdin: vector.text,
            });

            assert.equal(ran.stderr, "");
            assert.deepEqual(JSON.parse(ran.stdout), { id: vector.id });
            assert.equal(ran.status, 0);
          });
        }

        test("takes the text as an argument too, and prints the id alone as a table", async () => {
          const [vector] = VECTORS.resultIds;
          const ran = await machine.run(shell, {
            args: ["--result-id", "--table", "--", vector.text],
          });

          assert.equal(ran.stdout.trim(), vector.id);
          assert.equal(ran.status, 0);
        });

        test("names the model the environment names", async () => {
          const vector = VECTORS.resultIds.find((each) => each.model === "unbiased");
          const ran = await machine.run(shell, {
            args: ["--result-id", "--", vector.text],
            env: { DETOXIFY_MODEL: "unbiased" },
          });

          assert.deepEqual(JSON.parse(ran.stdout), { id: vector.id });
        });

        test("calls nobody, and needs no key", async () => {
          // The address is one nothing listens on: a request would be a network error.
          const ran = await machine.run(shell, {
            args: ["--result-id", "--base-url", "http://127.0.0.1:1", "--", "hello"],
          });

          assert.equal(ran.status, 0, ran.stderr);
        });
      });

      describe("--verify-webhook", () => {
        for (const vector of VECTORS.verifications) {
          test(vector.name, async () => {
            const ran = await machine.run(shell, {
              args: deliveryOptions(vector),
              env: {
                DETOXIFY_SH_TEST_NOW: String(vector.now),
                DETOXIFY_WEBHOOK_SECRET: vector.secret,
              },
              stdin: vector.body,
            });

            // Nothing printed may hold the secret, genuine or not.
            assert.ok(!`${ran.stdout}${ran.stderr}`.includes(vector.secret));

            if (vector.valid) {
              assert.equal(ran.stderr, "");
              assert.equal(ran.status, 0);
              // The script names fields as the API does: result_id, not resultId.
              const { result_id: resultId, ...rest } = JSON.parse(ran.stdout);

              assert.deepEqual({ ...rest, resultId }, vector.event);

              return;
            }

            assert.equal(ran.stdout.trim(), "");
            assert.equal(ran.status, 10, ran.stderr);
            const { error } = JSON.parse(ran.stderr);

            assert.equal(error.kind, "Detoxify");
            assert.equal(error.code, "invalid_webhook");
            assert.equal(error.status, null);
          });
        }

        for (const [index, vector] of VECTORS.signatures.entries()) {
          test(`signature ${index} of the vectors is found genuine`, async () => {
            const ran = await machine.run(shell, {
              args: [
                "--verify-webhook",
                "--webhook-id",
                vector.id,
                "--webhook-timestamp",
                String(vector.timestamp),
                "--webhook-signature",
                vector.signature,
              ],
              env: {
                DETOXIFY_SH_TEST_NOW: String(vector.timestamp),
                DETOXIFY_WEBHOOK_SECRET: vector.secret,
              },
              stdin: vector.body,
            });

            // Genuine: whether it is also an event is the body's affair.
            assert.ok(
              ran.status === 0 || /is not an event/.test(ran.stderr),
              `${ran.status} ${ran.stderr}`,
            );
          });
        }

        test("reads the secret from a file, with or without a line break at its end", async () => {
          const [vector] = VECTORS.verifications;

          for (const ending of ["", "\\n", "\\r\\n"]) {
            const ran = await machine.run(shell, {
              args: [...deliveryOptions(vector), "--webhook-secret-file", "secret"],
              before: `printf '%s${ending}' '${vector.secret}' > secret`,
              env: { DETOXIFY_SH_TEST_NOW: String(vector.now) },
              stdin: vector.body,
            });

            assert.equal(ran.status, 0, ran.stderr);
          }
        });

        test("reads the body from a file too, and prints a table", async () => {
          const [vector] = VECTORS.verifications;
          const ran = await machine.run(shell, {
            args: [...deliveryOptions(vector), "--table", "--file", "-"],
            env: {
              DETOXIFY_SH_TEST_NOW: String(vector.now),
              DETOXIFY_WEBHOOK_SECRET: vector.secret,
            },
            stdin: vector.body,
          });

          assert.equal(ran.status, 0, ran.stderr);
          assert.match(ran.stdout, /^type +analysis\.completed$/m);
          assert.match(ran.stdout, /^toxicity +0\.0007$/m);
        });

        test("uses the clock when not told the time, so an old delivery is refused", async () => {
          const [vector] = VECTORS.verifications;
          const ran = await machine.run(shell, {
            args: deliveryOptions(vector),
            env: { DETOXIFY_WEBHOOK_SECRET: vector.secret },
            stdin: vector.body,
          });

          assert.equal(ran.status, 10);
          assert.equal(JSON.parse(ran.stderr).error.code, "invalid_webhook");
        });

        test("refuses to check anything without a secret, and never takes one as an option", async () => {
          const [vector] = VECTORS.verifications;
          const none = await machine.run(shell, {
            args: deliveryOptions(vector),
            env: { DETOXIFY_SH_TEST_NOW: String(vector.now) },
            stdin: vector.body,
          });

          assert.equal(none.status, 10);
          assert.equal(JSON.parse(none.stderr).error.code, "invalid_configuration");

          const asOption = await machine.run(shell, {
            args: [...deliveryOptions(vector), "--webhook-secret", vector.secret],
            stdin: vector.body,
          });

          assert.equal(asOption.status, 2);
        });

        test("needs no key, and is not client mode's to refuse", async () => {
          const [vector] = VECTORS.verifications;
          const ran = await machine.run(shell, {
            args: [...deliveryOptions(vector), "--mode", "client"],
            env: {
              DETOXIFY_SH_TEST_NOW: String(vector.now),
              DETOXIFY_WEBHOOK_SECRET: vector.secret,
            },
            stdin: vector.body,
          });

          assert.equal(ran.status, 0, ran.stderr);
        });
      });
    });
  }
}
