/**
 * Runs detoxify.sh for the tests: on this machine, or on another one over ssh.
 *
 * Every run is a small shell script piped to a shell (`sh -s` here, `ssh <host> bash -s`
 * there), so a run is the same thing in both places and a long text never has to fit in a
 * command line. A machine reached over ssh needs neither Node nor a copy of this
 * repository: the script under test is sent the same way, and its requests come back
 * through a tunnel to the server the tests started here.
 *
 *   DETOXIFY_TEST_HOSTS=linux-box,windows-box   also run on these ssh hosts
 *   DETOXIFY_TEST_SHELLS=dash,bash              only these shells (default: all found)
 */
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { randomBytes } from "node:crypto";

const SCRIPT = readFileSync(new URL("../detoxify.sh", import.meta.url), "utf8");
const SHELLS = ["sh", "dash", "bash"];
/** Every variable the script reads, so a run starts from none of them. */
const VARIABLES = [
  "DETOXIFY_API_KEY",
  "DETOXIFY_MODE",
  "DETOXIFY_PUBLISHABLE_KEY",
  "DETOXIFY_PUBLISHABLE_KEY_COMMAND",
  "DETOXIFY_MODEL",
  "DETOXIFY_BASE_URL",
  "DETOXIFY_FORMAT",
  "DETOXIFY_THRESHOLD",
  "DETOXIFY_TIMEOUT",
  "DETOXIFY_MAX_RETRIES",
  "DETOXIFY_SPLIT",
  "DETOXIFY_CACHE",
  "DETOXIFY_CACHE_DIR",
  "DETOXIFY_CACHE_SIZE",
  "DETOXIFY_WEBHOOK_SECRET",
  "DETOXIFY_SH_TEST_NOW",
  "XDG_CACHE_HOME",
];

export const scriptSource = SCRIPT;

/** A string as one word of a shell command. */
export function quote(text) {
  return `'${String(text).replaceAll("'", `'\\''`)}'`;
}

/** Bytes as printf formats of octal escapes, a few hundred bytes to a format. */
function octalChunks(bytes, size = 400) {
  const chunks = [];

  for (let at = 0; at < bytes.length; at += size) {
    chunks.push(
      [...bytes.subarray(at, at + size)]
        .map((byte) => `\\${byte.toString(8).padStart(3, "0")}`)
        .join(""),
    );
  }

  return chunks;
}

function marker(name) {
  return `${name}_${randomBytes(8).toString("hex")}`;
}

function execute(command, args, input) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { stdio: ["pipe", "pipe", "pipe"] });
    const out = [];
    const err = [];

    child.stdout.on("data", (chunk) => out.push(chunk));
    child.stderr.on("data", (chunk) => err.push(chunk));
    child.on("error", reject);
    child.on("close", (status) =>
      resolve({
        status,
        stdout: Buffer.concat(out).toString("utf8"),
        stderr: Buffer.concat(err).toString("utf8"),
      }),
    );
    child.stdin.on("error", () => {});
    child.stdin.end(input);
  });
}

/** One machine the script runs on: this one (`host` null) or an ssh host. */
export class Machine {
  constructor(host) {
    this.host = host;
    this.name = host ?? "local";
    this.runs = 0;
  }

  /** Runs a shell script on the machine and returns its status and output. */
  async shell(script) {
    const result = this.host
      ? await execute("ssh", ["-o", "BatchMode=yes", this.host, "bash -s"], script)
      : await execute("sh", ["-s"], script);

    return result;
  }

  /**
   * Puts the script on the machine and finds its shells. `serverUrl` is a server on this
   * machine; `this.url` is where the script reaches it from there. Tests that call no
   * server give none, and then no tunnel is opened.
   */
  async start(serverUrl) {
    const end = marker("SCRIPT");
    const { status, stdout, stderr } = await this.shell(
      [
        `dir=$(mktemp -d "\${TMPDIR:-/tmp}/detoxify-test.XXXXXX") || exit 1`,
        `cat > "$dir/detoxify.sh" <<'${end}'`,
        SCRIPT.replace(/\n$/, ""),
        end,
        `echo "dir=$dir"`,
        ...SHELLS.map((name) => `command -v ${name} >/dev/null 2>&1 && echo "shell=${name}"`),
        "exit 0",
      ].join("\n"),
    );

    if (status !== 0) throw new Error(`${this.name}: could not set up: ${stderr}`);
    const lines = stdout.split(/\r?\n/);

    this.dir = lines.find((line) => line.startsWith("dir="))?.slice(4);
    if (!this.dir) throw new Error(`${this.name}: no directory: ${stdout}${stderr}`);
    const wanted = process.env.DETOXIFY_TEST_SHELLS?.split(",").filter(Boolean);

    this.shells = lines
      .filter((line) => line.startsWith("shell="))
      .map((line) => line.slice(6))
      .filter((name) => !wanted || wanted.includes(name));

    this.url = serverUrl;
    if (this.host && serverUrl) {
      const port = Number(new URL(serverUrl).port);
      const remotePort = 20000 + Math.floor(Math.random() * 20000);

      this.tunnel = spawn(
        "ssh",
        [
          "-N",
          "-o",
          "BatchMode=yes",
          "-o",
          "ExitOnForwardFailure=yes",
          "-R",
          `${remotePort}:127.0.0.1:${port}`,
          this.host,
        ],
        { stdio: "ignore" },
      );
      this.url = `http://127.0.0.1:${remotePort}`;
      await this.reachable();
    }
  }

  /** Waits until the tunnel carries a request. */
  async reachable() {
    for (let tries = 0; tries < 40; tries += 1) {
      const { status } = await this.shell(
        `curl -s -o /dev/null --max-time 2 ${quote(`${this.url}/_requests/none`)}`,
      );

      if (status === 0) return;
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    throw new Error(`${this.name}: the tunnel to the test server did not open`);
  }

  async stop() {
    this.tunnel?.kill();
    if (this.dir) await this.shell(`rm -rf ${quote(this.dir)}`);
  }

  /**
   * Runs detoxify.sh under `shell`. `env` are the only DETOXIFY_ variables it sees;
   * `stdin` is its standard input; `before` is shell to run first, in the directory.
   * The cache is a directory of this run's own unless `env` names one.
   */
  async run(shell, { args = [], env = {}, stdin, before = "" } = {}) {
    const boundary = marker("BOUNDARY");
    const end = marker("TEXT");
    const settings = { DETOXIFY_CACHE_DIR: `cache-${(this.runs += 1)}`, ...env };
    const input = stdin === undefined ? undefined : Buffer.from(stdin, "utf8");

    const script = Buffer.concat(
      [
        `cd ${quote(this.dir)} || exit 97`,
        "rm -f waits out err input",
        ...(input === undefined
          ? []
          : input.length === 0
            ? [": > input"]
            : input.includes(13)
              ? // A carriage return does not survive a script read by a Windows shell, so
                // such input is written by printf, each byte as an octal escape.
                octalChunks(input).map(
                  (chunk, index) => `printf '${chunk}' ${index === 0 ? ">" : ">>"} input`,
                )
              : // A here-document ends with a newline the text may not have.
                [`head -c ${input.length} > input <<'${end}'`, input, end]),
        `unset ${VARIABLES.join(" ")}`,
        ...Object.entries(settings).map(
          ([name, value]) => `${name}=${quote(value)}; export ${name}`,
        ),
        "DETOXIFY_SH_TEST_WAITS=waits; export DETOXIFY_SH_TEST_WAITS",
        before,
        `${shell} ./detoxify.sh ${args.map(quote).join(" ")} ${
          input === undefined ? "< /dev/null" : "< input"
        } > out 2> err`,
        `echo "$?"`,
        `echo ${boundary}`,
        "cat waits 2>/dev/null",
        `echo ${boundary}`,
        "cat out",
        `echo; echo ${boundary}`,
        "cat err",
        "",
      ].flatMap((part) => [
        Buffer.isBuffer(part) ? part : Buffer.from(part, "utf8"),
        Buffer.from("\n"),
      ]),
    );
    const result = await this.shell(script);
    const parts = result.stdout.split(new RegExp(`${boundary}\\r?\\n`));

    if (parts.length !== 4) {
      throw new Error(`${this.name}: the run did not finish: ${result.stdout}${result.stderr}`);
    }

    return {
      status: Number(parts[0].trim()),
      waits: parts[1].split("\n").filter(Boolean).map(Number),
      stdout: parts[2].replace(/\n$/, ""),
      stderr: parts[3],
    };
  }
}

/** This machine, then each host in DETOXIFY_TEST_HOSTS, set up against a local server. */
export async function startMachines(serverUrl) {
  const hosts = (process.env.DETOXIFY_TEST_HOSTS ?? "").split(",").filter(Boolean);
  const machines = [new Machine(null), ...hosts.map((host) => new Machine(host))];

  if (process.env.DETOXIFY_TEST_HOSTS_ONLY) machines.shift();
  for (const machine of machines) await machine.start(serverUrl);

  return machines;
}
