#!/usr/bin/env node
/**
 * Builds and packs the package as npm would publish it, installs the tarball into a scratch
 * project, and loads it there with `import`, with `require`, and through TypeScript's
 * NodeNext and CommonJS resolution, so a broken `exports` map fails here instead of for a
 * customer.
 */
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const run = (command, args, cwd) =>
  execFileSync(command, args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] });
const scratch = mkdtempSync(join(tmpdir(), "detoxify-sh-pack-"));

try {
  run("node", ["scripts/build.mjs"], root);
  const tarball = run("npm", ["pack", "--json", "--pack-destination", scratch], root);
  const [{ filename, files }] = JSON.parse(tarball);
  const shipped = files.map((file) => file.path);

  if (shipped.some((path) => /\.test\.|^src\//.test(path))) {
    throw new Error(`the tarball ships tests or sources: ${shipped.join(", ")}`);
  }
  writeFileSync(join(scratch, "package.json"), JSON.stringify({ name: "scratch", private: true }));
  run("npm", ["install", "--no-audit", "--no-fund", join(scratch, filename)], scratch);
  run("npm", ["install", "--no-audit", "--no-fund", "typescript@5", "@types/node"], scratch);

  writeFileSync(
    join(scratch, "esm.mjs"),
    'import { Detoxify, RateLimitError, VERSION } from "detoxify-sh";\n' +
      "if (typeof Detoxify !== 'function' || typeof RateLimitError !== 'function') process.exit(1);\n" +
      'import { redisStore } from "detoxify-sh/cache/redis";\n' +
      'import { sqlStore } from "detoxify-sh/cache/sql";\n' +
      "if (typeof redisStore !== 'function' || typeof sqlStore !== 'function') process.exit(1);\n" +
      "console.log('import', VERSION);\n",
  );
  writeFileSync(
    join(scratch, "cjs.cjs"),
    'const { Detoxify, DetoxifyError, VERSION } = require("detoxify-sh");\n' +
      "if (!(new Detoxify({ apiKey: null }) instanceof Detoxify) || typeof DetoxifyError !== 'function') process.exit(1);\n" +
      'const { redisStore } = require("detoxify-sh/cache/redis");\n' +
      'const { sqlStore } = require("detoxify-sh/cache/sql");\n' +
      "if (typeof redisStore !== 'function' || typeof sqlStore !== 'function') process.exit(1);\n" +
      "console.log('require', VERSION);\n",
  );
  writeFileSync(
    join(scratch, "typed.ts"),
    'import { Detoxify, type AnalyzeResult } from "detoxify-sh";\n' +
      "const pending: Promise<AnalyzeResult> = new Detoxify().analyze('hi');\n" +
      "void pending;\n" +
      'import { redisStore } from "detoxify-sh/cache/redis";\n' +
      'import { sqlStore, type SqlStore } from "detoxify-sh/cache/sql";\n' +
      "const kept: SqlStore = sqlStore({ query: async () => [] }, { dialect: 'postgres' });\n" +
      "new Detoxify({ cache: kept, cacheTimeoutMs: 100 });\n" +
      "new Detoxify({ cache: redisStore({ get: async () => null, setEx: async () => 'OK' }) });\n",
  );
  process.stdout.write(run("node", ["esm.mjs"], scratch));
  process.stdout.write(run("node", ["cjs.cjs"], scratch));
  for (const [module, resolution] of [
    ["NodeNext", "NodeNext"],
    ["CommonJS", "Node10"],
  ]) {
    run(
      "npx",
      [
        "--no-install",
        "tsc",
        "--noEmit",
        "--strict",
        "--module",
        module,
        "--moduleResolution",
        resolution,
        "--target",
        "ES2022",
        "--types",
        "node",
        "typed.ts",
      ],
      scratch,
    );
    console.log(`types (${module})`);
  }
  console.log(`pack check passed: ${filename}, ${shipped.length} files`);
} finally {
  rmSync(scratch, { force: true, recursive: true });
}
