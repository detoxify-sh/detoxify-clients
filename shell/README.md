# detoxify.sh for the shell

The command-line client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text,
from one command. It is one POSIX shell script that needs only `curl` and the standard
utilities, and runs on macOS, Linux and Windows (Git Bash, MSYS2 or WSL).

```sh
curl -fsSLO https://raw.githubusercontent.com/detoxify-sh/detoxify-clients/refs/tags/shell/v1.0.4/shell/detoxify.sh
chmod +x detoxify.sh
```

```sh
export DETOXIFY_API_KEY=dtx_…
./detoxify.sh "You are a wonderful person"
```

```json
{
  "model": "original",
  "scores": {
    "toxicity": 0.0007,
    "severe_toxicity": 0.0001,
    "obscene": 0.0002,
    "threat": 0.00014,
    "insult": 0.00018,
    "identity_attack": 0.00014
  }
}
```

The six scores are probabilities from 0 to 1. Your script chooses the thresholds, and
`--threshold` turns one into an exit status:

```sh
if ! ./detoxify.sh --quiet --threshold 0.8 "$comment"; then
  echo "Hold the comment for review"
fi
```

The text is the arguments (joined by a space), a file (`-f comment.txt`), or standard input
(`some-command | ./detoxify.sh`). Put `--` before a text that starts with a dash.

## Configuration

Every setting is an option, with an environment variable as its default. An option always
overrides its variable.

| Option                  | Variable               | Meaning                                                  |
| ----------------------- | ---------------------- | -------------------------------------------------------- |
| `-k`, `--api-key KEY`   | `DETOXIFY_API_KEY`     | Your API key. Empty calls without a key.                 |
| `-u`, `--base-url URL`  | `DETOXIFY_BASE_URL`    | The API's address. Default `https://api.detoxify.sh`.    |
| `--json`, `--table`     | `DETOXIFY_FORMAT`      | Print JSON (`json`, the default) or a table (`table`).   |
| `-t`, `--threshold N`   | `DETOXIFY_THRESHOLD`   | Exit with status 1 when any score is N or higher.        |
| `-q`, `--quiet`         |                        | Print nothing on success.                                |
| `-f`, `--file FILE`     |                        | Read the text from a file; `-` is standard input.        |
| `-s`, `--segments`      |                        | One result for each part of a long text; see Long texts. |
| `--no-split`, `--split` | `DETOXIFY_SPLIT`       | `0` sends a long text whole. Default `1`.                |
| `--timeout SECONDS`     | `DETOXIFY_TIMEOUT`     | How long one try may take. Default 30.                   |
| `--retries N`           | `DETOXIFY_MAX_RETRIES` | Tries after the first. Default 2; 0 makes one try only.  |
| `--no-cache`, `--cache` | `DETOXIFY_CACHE`       | `0` neither keeps nor reuses results. Default `1`.       |
| `--cache-dir DIR`       | `DETOXIFY_CACHE_DIR`   | Where results are kept; see Caching.                     |
| `--cache-size N`        | `DETOXIFY_CACHE_SIZE`  | How many results are kept. Default 1000; 0 turns it off. |
| `--clear-cache`         |                        | Delete the kept results and exit.                        |
| `-h`, `--help`          |                        | Show the options.                                        |
| `-V`, `--version`       |                        | Show the version.                                        |

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Prefer the variable to `--api-key`: an option is
visible to other users of the machine while the command runs. The script itself hands the key
to `curl` in a private file, never as an argument.

`--table` prints the scores for reading:

```
toxicity         0.0007
severe_toxicity  0.0001
obscene          0.0002
threat           0.00014
insult           0.00018
identity_attack  0.00014
```

## Long texts

The API takes up to 20,000 characters in one request. They are counted in UTF-16 code units:
a character above U+FFFF (most emoji) counts 2 and every other character 1. A longer text is
sent as several requests, one after another, each cut after a sentence where one ends in
reach, otherwise after a word.

- By default the command prints one result: for each score, the highest among the segments. A
  text is as toxic as its worst part.
- With `--segments` it prints a JSON array with one result for each segment, in order. It is
  always an array, of one result for a text that fits in one request.

Each segment is a request of its own: it is charged, retried and cached as one. If a segment
fails, its error is reported and the rest are not sent. With `--no-split` a long text is sent
whole and the API refuses it as an invalid request.

## Errors

An error prints nothing on standard output. On standard error it prints one line of JSON, or
with `--table` a few lines for reading:

```json
{
  "error": {
    "kind": "QuotaExceeded",
    "code": "quota_exceeded",
    "status": 429,
    "message": "…",
    "help_url": "https://…",
    "retry_after": null,
    "details": null
  }
}
```

- `kind`: the kind of problem, as in the table below;
- `code`: the API's stable error code (null for a network problem);
- `status`: the HTTP status (null if no response arrived);
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: how many seconds the API asked to wait, if it said.

Each kind of problem has its own exit status:

| Status | Kind                 | When                                                                     |
| ------ | -------------------- | ------------------------------------------------------------------------ |
| 0      |                      | The text was scored.                                                     |
| 1      |                      | A score reached `--threshold`.                                           |
| 2      |                      | The command was used wrongly; nothing was sent.                          |
| 10     | `Detoxify`           | Any other error, such as a code newer than this script.                  |
| 11     | `InvalidRequest`     | The text is empty or too long (`invalid_request`, `payload_too_large`).  |
| 12     | `Authentication`     | The API key was not accepted.                                            |
| 13     | `QuotaExceeded`      | The free plan's month, or the anonymous day, is used up. See `help_url`. |
| 14     | `AccountSuspended`   | Unpaid usage must be paid first. See `help_url`.                         |
| 15     | `RateLimit`          | Too many requests in a short time.                                       |
| 16     | `ServiceUnavailable` | The service could not answer right now.                                  |
| 17     | `Network`            | The API could not be reached, or did not answer in time.                 |

```sh
./detoxify.sh --quiet "$comment"
case $? in
  0) ;;
  13 | 14) echo "Time to look at the plan" ;;
  *) echo "Could not score it" ;;
esac
```

## Retries

These are retried up to `--retries` times:

- rate limits;
- a busy or briefly unavailable service;
- a failed or timed-out analysis;
- network failures.

The command waits as long as the API asks, up to 60 seconds, or else backs off exponentially
from half a second. Quota, suspension, key and validation errors are not retried.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The command remembers recent results on disk, so analyzing the same text again answers at
once, without calling the API or being charged. It keeps up to `--cache-size` results (the
least recently used go first), each for six hours after it was fetched, however often it is
read. Errors are never kept.

Results are kept in `$XDG_CACHE_HOME/detoxify.sh`, or `~/.cache/detoxify.sh` without that
variable, in a directory only you can read. Each file is named by a SHA-256 of the address
and the text and holds the scores: the text itself is never written. Naming them needs
`sha256sum`, `shasum` or `openssl`; without any of the three nothing is kept. Turn it off with
`--no-cache` or `DETOXIFY_CACHE=0`, and empty it with `--clear-cache`.

## Testing

The tests need Node 22 or later. They run the script under every shell they find (`sh`,
`dash`, `bash`):

```sh
cd shell && node --test test/conformance.test.mjs test/cli.test.mjs
```

`DETOXIFY_TEST_HOSTS=one-host,another` also runs them on those machines over `ssh`, which
need `bash` and `curl` but neither Node nor this repository.
