#!/usr/bin/env node
/**
 * Builds the package twice from one source: ES modules in dist/esm and CommonJS in dist/cjs,
 * each with its own type declarations, so `import` and `require` both work and both are typed.
 * dist/cjs gets a package.json saying so, because this package's own says "module".
 */
import { execFileSync } from "node:child_process";
import { rmSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const tsc = (...args) =>
  execFileSync("npx", ["--no-install", "tsc", "-p", "tsconfig.build.json", ...args], {
    cwd: root,
    stdio: "inherit",
  });

rmSync(`${root}dist`, { force: true, recursive: true });
tsc();
tsc("--module", "CommonJS", "--moduleResolution", "Node10", "--outDir", "dist/cjs");
writeFileSync(`${root}dist/cjs/package.json`, `${JSON.stringify({ type: "commonjs" })}\n`);
