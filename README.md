# Detoxify API clients

Official client libraries for the [Detoxify API](https://detoxify.sh): toxicity scores for any text,
from one call. Each is small, has few or no dependencies, and behaves the same way: the same
errors, the same retries, the same defaults.

| Language                  | Package                                                                                            | Install                                    |
| ------------------------- | -------------------------------------------------------------------------------------------------- | ------------------------------------------ |
| Node.js (JS & TypeScript) | [`detoxify-sh`](https://www.npmjs.com/package/detoxify-sh)                                         | `npm install detoxify-sh`                  |
| Python                    | [`detoxify-sh`](https://pypi.org/project/detoxify-sh/)                                             | `pip install detoxify-sh`                  |
| Ruby                      | [`detoxify-sh`](https://rubygems.org/gems/detoxify-sh)                                             | `gem install detoxify-sh`                  |
| PHP                       | [`detoxify-sh/detoxify-sh`](https://packagist.org/packages/detoxify-sh/detoxify-sh)                | `composer require detoxify-sh/detoxify-sh` |
| Java                      | [`sh.detoxify:detoxify-client`](https://central.sonatype.com/artifact/sh.detoxify/detoxify-client) | Maven or Gradle, see [java/](java/)        |
| .NET and ASP.NET Core     | [`DetoxifySh`](https://www.nuget.org/packages/DetoxifySh)                                          | `dotnet add package DetoxifySh`            |
| Go                        | [`detoxify.sh/go/v2`](https://pkg.go.dev/detoxify.sh/go/v2)                                        | `go get detoxify.sh/go/v2`                 |
| Rust                      | [`detoxify-sh`](https://crates.io/crates/detoxify-sh)                                              | `cargo add detoxify-sh`                    |
| Elixir                    | [`detoxify_sh`](https://hex.pm/packages/detoxify_sh)                                               | in `mix.exs`, see [elixir/](elixir/)       |
| Swift                     | `DetoxifySh` (SwiftPM, this repository)                                                            | in `Package.swift`, see [swift/](swift/)   |
| Dart                      | [`detoxify_sh`](https://pub.dev/packages/detoxify_sh)                                              | `dart pub add detoxify_sh`                 |
| Shell (a command)         | [`detoxify.sh`](shell/), one script in this repository                                             | `curl` it, see [shell/](shell/)            |

Each folder's README has a quick start, configuration, errors and retries for its language:
[node](node/), [python](python/), [ruby](ruby/), [php](php/), [java](java/), [dotnet](dotnet/),
[go](go/), [rust](rust/), [elixir](elixir/), [swift](swift/), [dart](dart/), [shell](shell/).

## What every client does

- **One call.** `analyze(text)` returns the model and six scores from 0 to 1: `toxicity`,
  `severe_toxicity`, `obscene`, `threat`, `insult` and `identity_attack`.
- **Long texts in parts.** The API takes up to 12,000 characters in one request. A longer text
  is sent as several, cut between sentences, and `analyze` returns each score's highest among
  them; a second call returns every segment's own scores. Each segment is charged as a
  request. An option turns splitting off.
- **Your key from the environment.** `DETOXIFY_API_KEY` is read unless you pass a key. Without
  one, calls are anonymous and limited to a few a day.
- **In a browser or an app, without your key.** Your API key stays on your server, which
  mints a short-lived publishable key (`createPublishableKey`) for a page or an app to call
  the API with. A client in client mode takes that key, or a function that fetches one and
  is called again when it expires; it refuses an API key, never reads `DETOXIFY_API_KEY`,
  and cannot mint. A key can be locked to your site, capped, and locked to one device: the
  Node.js (and browser), Swift, Java, .NET and Go clients sign each request with a device
  key themselves, and Dart and Rust with a signing function you give them.
- **Later, to a webhook.** `submit(text, environment)` hands a text over and returns at once
  with the id its result will have; when it is scored, the webhooks you gave that environment
  are sent the result. `getResult(id)` fetches it and `waitForResult(id)` asks until it is
  there. `submitLarge` does the same for a text too long for one request, a submission for
  each segment. `verifyWebhook(secret, headers, body)` checks that a delivery is genuine and
  returns what it says, and `resultId(text)` computes the id a text's result has, both
  without a request or a key. Asynchronous calls need a paid plan and your API key.
- **Errors you can branch on.** Every error has the API's stable code and a class per kind:
  invalid request, authentication, permission denied, quota exceeded, account suspended, rate
  limited, service unavailable, network. The shell command has an exit status per kind.
- **Retries that respect the API.** Rate limits, a busy service and network failures are
  retried twice by default, waiting as long as the API asks (up to 60 seconds) or backing off
  from half a second. Quota, key and validation errors are not retried. A call the API served
  but whose answer was lost is charged again when retried.
- **Repeated texts answered from memory.** Each client keeps its last 1,000 results for six
  hours, so analyzing the same text again costs nothing. Tune it or turn it off when you make
  the client. The shell command, a new process each time, keeps them on disk.

## Development

Every client is tested against the same cases ([conformance/cases.json](conformance/cases.json)),
played by a stand-in API ([conformance/server.mjs](conformance/server.mjs), Node 18+). The
first six languages' test commands start it themselves, as the shell's do. Go, Rust, Elixir, Swift and Dart run
the cases only when `DETOXIFY_CONFORMANCE_URL` names a running one, and skip them otherwise:

```sh
node conformance/server.mjs   # prints its address, e.g. http://127.0.0.1:53124
export DETOXIFY_CONFORMANCE_URL=http://127.0.0.1:53124
```

| Language | Test                                                    |
| -------- | ------------------------------------------------------- |
| node     | `cd node && npm install && npm test`                    |
| python   | `cd python && uv run pytest`                            |
| ruby     | `cd ruby && bundle install && bundle exec rake`         |
| php      | `composer install && composer test && composer analyse` |
| java     | `cd java && mvn test`                                   |
| dotnet   | `cd dotnet && dotnet test tests/DetoxifySh.Tests`       |
| go       | `cd go && go test -race ./...`                          |
| rust     | `cd rust && cargo test --all-features`                  |
| elixir   | `cd elixir && mix deps.get && mix test`                 |
| swift    | `swift test` (Package.swift is at the root)             |
| dart     | `cd dart && dart pub get && dart test`                  |
| shell    | `cd shell && node --test test/*.test.mjs`               |

All the packages share one version, in [VERSION](VERSION). Each is released by a tag of its
own: `node/v<VERSION>` publishes the Node.js package, `rust/v<VERSION>` the crate, and so on
(`.github/workflows/release.yml`). Go is released by `go/v<VERSION>` and the shell script by
`shell/v<VERSION>`, the tag its install line fetches it at. PHP and Swift share
`v<VERSION>`, because Packagist and SwiftPM read only a repository's plain tags.

## License

MIT: see [LICENSE](LICENSE).
