# Changelog

## 2.1.2

- The default model is named `detoxify` (it was `original`), as the API now names it.
  `resultId` computes the id the API gives a result of the default model, and a cache
  store's key for it is made with the new name, so entries written by 2.1.1 are not read.
  Name `detoxify` where you named `original`: the API refuses the old name.

## 2.1.1

- Released with every other client at one version, 2.1.1.

## 2.1.0

- Asynchronous calls, for a server with a paid plan: `submit` hands a text over and returns
  the id its result will have, and `submitLarge` does so for each segment of a long text.
  `getResult` fetches a result by its id and `waitForResult` asks until it is there.
- `verifyWebhook` checks that a request to your webhook is a genuine delivery and returns
  its `WebhookEvent`; `resultId` computes a text's result id without a request. Neither
  needs a client or `dart:io`.
- `plan_required` is a `PermissionDeniedException`.

## 2.0.2

- Released with every other client at one version, 2.0.2.

## 2.0.1

- Released with every other client at one version, 2.0.1.
- Every result is kept in a cache store under one key format, `detoxify:v4:`, whose hash
  takes in the model's name (`detoxify` when none is named), so results are not shared with
  a client older than this one.
- Every model's answer is read by one rule: `toxicity` must be there, and each other score
  is null when the answer does not have it.

## 2.0.0

- Released with every other client at one version, 2.0.0.
- `Scores.sexualExplicit`: a seventh score, from the models that have it (`unbiased`).
- A named model's results are kept in a cache store under a new key prefix,
  `detoxify:v3:`, so they are not shared with a client older than this one.

## 1.3.0

- Released with every other client at one version, 1.3.0.
- A model can be named for the client and for one call. A model other than the default
  may return only `toxicity`, so the other five scores are now nullable.

## 1.2.0

- Released with every other client at one version, 1.2.0.

## 1.1.1

- Released with every other client at one version, 1.1.1.

## 1.1.0

- Client mode, for Flutter apps: a publishable key your server mints, or a function that
  fetches one and is called again when it expires. In client mode an API key is refused and
  `DETOXIFY_API_KEY` is never read.
- Client mode is the default in a Flutter app (`DetoxifyMode.platformDefault`), and wherever
  a `publishableKey`, a `publishableKeyProvider` or a `deviceKey` is given. Server mode is
  the default everywhere else. `mode:` overrides either.
- `createPublishableKey`, for your server.
- `DeviceKey`: sign each request with a key held on the device, so a copied publishable key
  is useless elsewhere.
- `PermissionDeniedException`, for a publishable key used where it is not allowed.

## 1.0.4

- Released with every other client at one version, 1.0.4.

## 1.0.3

- Released with every other client at one version, 1.0.3.

## 1.0.2

- No change to this client. Released with every other client at one version, 1.0.2.

## 1.0.1

- Released with every other client at one version, 1.0.1.

## 0.1.0

- First release: `Detoxify.analyze`, an exception class per kind of error, retries with
  backoff and `Retry-After`, and an in-memory cache of recent results.
