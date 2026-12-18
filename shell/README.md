# detoxify.sh for the shell

The command-line client for the [Detoxify API](https://detoxify.sh): toxicity scores for any text,
from one command. It is one POSIX shell script that needs only `curl` and the standard
utilities, and runs on macOS, Linux and Windows (Git Bash, MSYS2 or WSL).

```sh
curl -fsSLO https://raw.githubusercontent.com/detoxify-sh/detoxify-clients/refs/tags/shell/v2.0.1/shell/detoxify.sh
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

The six scores are probabilities from 0 to 1 (only `toxicity` is certain to be there, and
another model may return it alone; see Models). Your script chooses the thresholds, and `--threshold` turns one into an exit status:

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

| Option                              | Variable                           | Meaning                                                  |
| ----------------------------------- | ---------------------------------- | -------------------------------------------------------- |
| `-k`, `--api-key KEY`               | `DETOXIFY_API_KEY`                 | Your API key. Empty calls without a key.                 |
| `--mode MODE`                       | `DETOXIFY_MODE`                    | `server` or `client`; see Publishable keys.              |
| `--publishable-key KEY`             | `DETOXIFY_PUBLISHABLE_KEY`         | Client mode: the publishable key to call with.           |
| `--publishable-key-command COMMAND` | `DETOXIFY_PUBLISHABLE_KEY_COMMAND` | Client mode: a command that prints one.                  |
| `-m`, `--model NAME`                | `DETOXIFY_MODEL`                   | The model to score with; see Models.                     |
| `-u`, `--base-url URL`              | `DETOXIFY_BASE_URL`                | The API's address. Default `https://api.detoxify.sh`.    |
| `--json`, `--table`                 | `DETOXIFY_FORMAT`                  | Print JSON (`json`, the default) or a table (`table`).   |
| `-t`, `--threshold N`               | `DETOXIFY_THRESHOLD`               | Exit with status 1 when any score is N or higher.        |
| `-q`, `--quiet`                     |                                    | Print nothing on success.                                |
| `-f`, `--file FILE`                 |                                    | Read the text from a file; `-` is standard input.        |
| `-s`, `--segments`                  |                                    | One result for each part of a long text; see Long texts. |
| `--no-split`, `--split`             | `DETOXIFY_SPLIT`                   | `0` sends a long text whole. Default `1`.                |
| `--timeout SECONDS`                 | `DETOXIFY_TIMEOUT`                 | How long one try may take. Default 30.                   |
| `--retries N`                       | `DETOXIFY_MAX_RETRIES`             | Tries after the first. Default 2; 0 makes one try only.  |
| `--no-cache`, `--cache`             | `DETOXIFY_CACHE`                   | `0` neither keeps nor reuses results. Default `1`.       |
| `--cache-dir DIR`                   | `DETOXIFY_CACHE_DIR`               | Where results are kept; see Caching.                     |
| `--cache-size N`                    | `DETOXIFY_CACHE_SIZE`              | How many results are kept. Default 1000; 0 turns it off. |
| `--clear-cache`                     |                                    | Delete the kept results and exit.                        |
| `--create-publishable-key`          |                                    | Mint a publishable key and exit; see Publishable keys.   |
| `-h`, `--help`                      |                                    | Show the options.                                        |
| `-V`, `--version`                   |                                    | Show the version.                                        |

Get an API key from the [console](https://console.detoxify.sh/keys/). Without one, calls are
anonymous and limited to a few a day. Prefer the variable to `--api-key`: an option is
visible to other users of the machine while the command runs. The script itself hands the key
to `curl` in a private file, never as an argument. Keep the key on machines you control;
anywhere else, use a publishable key: see Publishable keys.

`--table` prints the scores for reading:

```
toxicity         0.0007
severe_toxicity  0.0001
obscene          0.0002
threat           0.00014
insult           0.00018
identity_attack  0.00014
```

## Models

Without a model named, the API scores with its default model, `original`, which reads English
and returns six scores. Name another for every run with the variable, or for one run
with the option, which wins:

```sh
export DETOXIFY_MODEL=textdetox
./detoxify.sh "Ты замечательный человек"
./detoxify.sh --model original "You are a wonderful person"
```

```json
{ "model": "textdetox", "scores": { "toxicity": 0.0012 } }
```

`textdetox` reads many languages and returns only `toxicity`: the other five scores are not
in the JSON, and `--table` prints the one line. `--threshold` looks at the scores there are.
A script that reads a score should expect only `toxicity`, whatever the model:

```sh
toxicity=$(./detoxify.sh --table "$comment" | awk '$1 == "toxicity" { print $2 }')
```

- `textdetox` needs a paid plan. Without one the run ends with exit status 18
  (`PermissionDenied`, code `model_not_allowed`), and `help_url` says where to subscribe.
- A request to it costs more units than one to the default model.
- Its longest text is 1,500 characters. The command splits a longer one; see Long texts.

`unbiased` is English, like the default, and fairer to text that names an identity (a
religion, a race, a sexuality). It returns the six scores and a seventh, `sexual_explicit`,
which no other model has: it is the last field of the JSON and the last line of `--table`, and
`--threshold` looks at it too. It needs no paid plan and costs the same units, and its longest
text is 2,000 characters.

`multilingual` returns the same seven scores for text in English, French, Spanish, Italian,
Portuguese, Turkish or Russian. It needs no paid plan and costs the same units, and takes up
to 12,000 characters in one request.

`granite` is English and returns one score, `toxicity`, like `textdetox`. It is a small model
and the quickest to answer. It needs no paid plan and costs the same units, and takes up to
12,000 characters in one request.

A name is sent as it is given, so a model newer than this script can be named too. An empty
`--model` names none, whatever the variable says. Results are cached for each model apart.

## Publishable keys

Your API key must never be on a machine you do not control: a customer's computer, a kiosk, a
script you hand out, a web page. Your server mints a short-lived **publishable key** with it,
and the other machine calls the API directly with that. What the publishable key uses counts
against your account exactly as your own calls do.

On your server, with your API key:

```sh
./detoxify.sh --create-publishable-key \
  --expires-in 600 \
  --allowed-origin https://app.example.com \
  --max-units 200 \
  --label "session 42"
```

```json
{
  "id": "pk_…",
  "key": "dtxp_…",
  "expires_at": "2030-01-01T00:10:00.000Z",
  "allowed_origins": ["https://app.example.com"],
  "device_key": null,
  "max_units": 200,
  "label": "session 42"
}
```

`key` is what you send to the other machine. With `--table` each field is a line of its own,
which a script can read without a JSON tool (a lock that was not set shows as `-`):

```sh
key=$(./detoxify.sh --create-publishable-key --table --expires-in 600 | awk '$1 == "key" { print $2 }')
```

| Option                    | Meaning                                                              |
| ------------------------- | -------------------------------------------------------------------- |
| `--expires-in SECONDS`    | How long the key lasts. Default 3600, at most 86400.                 |
| `--allowed-origin ORIGIN` | Only pages of this origin may use it. Repeat the option for several. |
| `--device-key THUMBPRINT` | Only the device holding this device key may use it.                  |
| `--max-units N`           | The most the key may use.                                            |
| `--label TEXT`            | Shown beside its usage in the console. No personal data.             |

Only the locks you ask for are sent. A mint is retried like any call and never cached.

On the other machine, give the key itself, or better a command that prints one:

```sh
export DETOXIFY_PUBLISHABLE_KEY_COMMAND='curl -fsS https://app.example.com/detoxify-key'
./detoxify.sh "$comment"
```

The command is run by `sh -c`, with nothing on its standard input, when a key is first needed:
a text answered from the cache does not run it. When the API says the key has expired it is
run again and the request repeated at once, without using up a retry; a second expired key
in a row is the error. With `--publishable-key` (`DETOXIFY_PUBLISHABLE_KEY`) there is nowhere to
get another, so an expired key is exit status 12 (`publishable_key_expired`). Give one or the
other; an option overrides either variable.

The command must print one key on one line. If it exits with a status other than 0, nothing is
sent and the run ends with status 19: the error's `kind` is `KeyCommand`, and its `message`
holds the command's status and what it wrote on standard error (which is otherwise not shown).

Given a publishable key or a command that prints one, the script is in client mode without
being told; `--mode` (`DETOXIFY_MODE`) is there to say otherwise.

In client mode the script protects you from the mistake that matters. It never reads
`DETOXIFY_API_KEY`, it refuses `--api-key` and anything starting `dtx_` given or printed as a
publishable key, and it cannot mint. In server mode it refuses a publishable key the same way.
Each refusal is exit status 10 with the code `invalid_configuration`, made before anything is
sent, and its message never holds the key.

What each lock does:

- `--expires-in` always applies. Keep it short and let the key command fetch a new key.
- `--allowed-origin` stops other websites using the key: browsers say which page is calling
  and a page cannot change that. A program can claim any origin, so it does not stop a
  determined copier; the expiry and `--max-units` limit what one gets.
- `--max-units` caps what one key can use.
- `--device-key` locks the key to one device, which signs each request with a key of its own;
  the thumbprint is what an app using one of the other clients sends your server. This script
  can mint such a key but cannot use one: it has no way to sign.

A publishable key cannot be revoked alone. Deleting the API key that minted them stops all of
them within five minutes. The console's Usage page lists each publishable key, what it used and
how often it was refused.

## Long texts

The API takes up to 12,000 characters in one request, or as many as the model named takes
(2,000 for `unbiased`, 1,500 for `textdetox`). They are counted in UTF-16 code units:
a character above U+FFFF (most emoji) counts 2 and every other character 1. A longer text is
sent as several requests, one after another, each cut after a sentence where one ends in
reach, otherwise after a word.

- By default the command prints one result: for each score the model returns, the highest
  among the segments. A text is as toxic as its worst part.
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
- `code`: the API's stable error code; `invalid_configuration` for settings the script
  refuses (an API key in client mode, say), found before anything is sent; null for a network
  problem or a failed key command;
- `status`: the HTTP status (null if no response arrived);
- `message`: for people, and it may change;
- `details`: per-field problems, on `invalid_request`;
- `help_url`: where to subscribe, pay or sign up;
- `retry_after`: how many seconds the API asked to wait, if it said.

Each kind of problem has its own exit status:

| Status | Kind                 | When                                                                    |
| ------ | -------------------- | ----------------------------------------------------------------------- |
| 0      |                      | The text was scored.                                                    |
| 1      |                      | A score reached `--threshold`.                                          |
| 2      |                      | The command was used wrongly; nothing was sent.                         |
| 10     | `Detoxify`           | Any other error, such as a code newer than this script.                 |
| 11     | `InvalidRequest`     | The text is empty or too long (`invalid_request`, `payload_too_large`). |
| 12     | `Authentication`     | The key was not accepted, or a publishable key has expired.             |
| 13     | `QuotaExceeded`      | The month, the anonymous day or a publishable key's units are used up.  |
| 14     | `AccountSuspended`   | Unpaid usage must be paid first. See `help_url`.                        |
| 15     | `RateLimit`          | Too many requests in a short time.                                      |
| 16     | `ServiceUnavailable` | The service could not answer right now.                                 |
| 17     | `Network`            | The API could not be reached, or did not answer in time.                |
| 18     | `PermissionDenied`   | A key used where it is not allowed, or a model the plan does not have.  |
| 19     | `KeyCommand`         | The publishable key command failed; nothing was sent.                   |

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
from half a second. Quota, suspension, key, permission and validation errors are not retried.

A call the API served, but whose answer was lost on the way back, is charged again when it is
retried.

## Caching

The command remembers recent results on disk, so analyzing the same text again answers at
once, without calling the API or being charged. It keeps up to `--cache-size` results (the
least recently used go first), each for six hours after it was fetched, however often it is
read. Errors are never kept.

Results are kept in `$XDG_CACHE_HOME/detoxify.sh`, or `~/.cache/detoxify.sh` without that
variable, in a directory only you can read. Each file is named `v4-` and a SHA-256 of the
address, the model (`original` when none is named) and the text, and holds the scores: the
text itself is never written. Naming them needs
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
