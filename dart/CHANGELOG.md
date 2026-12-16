# Changelog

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
