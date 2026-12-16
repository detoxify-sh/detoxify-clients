package sh.detoxify.client;

/** Where a {@link Detoxify} client runs, which decides the kind of key it may hold. */
public enum Mode {
  /** On your server, with your API key ({@code dtx_…}). The default. */
  SERVER,
  /**
   * In an app on someone else's device, where an API key must never be: with a publishable key
   * ({@code dtxp_…}) your server minted. The client then refuses an API key instead of using
   * one where it could be read out of the app.
   */
  CLIENT
}
