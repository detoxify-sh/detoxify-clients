using System;
using System.Threading;
using System.Threading.Tasks;

namespace DetoxifySh
{
    /// <summary>
    /// The publishable key a <see cref="DetoxifyClient"/> in client mode is using, and how it gets
    /// another. <c>AddDetoxify</c> registers one as a singleton, so every client it makes shares
    /// one key instead of fetching its own; a client made with <c>new</c> makes its own.
    /// </summary>
    public sealed class DetoxifyPublishableKeys
    {
        internal const string ApiKeyPrefix = "dtx_";
        internal const string PublishableKeyPrefix = "dtxp_";

        private readonly object _gate = new object();
        private readonly Func<CancellationToken, Task<string>>? _provider;
        private string? _current;
        private Task<string>? _fetching;

        /// <summary>
        /// The keys for these settings: <see cref="DetoxifyOptions.PublishableKey"/> to start with
        /// and <see cref="DetoxifyOptions.PublishableKeyProvider"/> to fetch more. Holds nothing in
        /// server mode.
        /// </summary>
        /// <exception cref="DetoxifyException">With code <c>invalid_configuration</c>, if the publishable key given is an API key.</exception>
        public DetoxifyPublishableKeys(DetoxifyOptions options)
        {
            if (options is null) throw new ArgumentNullException(nameof(options));
            if (options.ResolvedMode != DetoxifyMode.Client) return;
            _provider = options.PublishableKeyProvider;
            _current = string.IsNullOrEmpty(options.PublishableKey) ? null : Checked(options.PublishableKey);
        }

        /// <summary>Whether an expired key can be replaced.</summary>
        internal bool CanRefresh => _provider is not null;

        /// <summary>The key to send, fetched if there is none yet; null when there is no key and no way to get one.</summary>
        internal Task<string?> GetAsync(CancellationToken cancellationToken)
        {
            lock (_gate)
            {
                if (_current is not null || _provider is null) return Task.FromResult(_current);
            }
            return FetchAsync(cancellationToken)!;
        }

        /// <summary>Fetches a key to replace <paramref name="stale"/>, unless a call beside this one already has.</summary>
        internal Task ReplaceAsync(string stale, CancellationToken cancellationToken)
        {
            lock (_gate)
            {
                if (_current == stale) _current = null;
            }
            return FetchAsync(cancellationToken);
        }

        // Asks the provider for a key. Calls in flight together share one fetch.
        private async Task<string> FetchAsync(CancellationToken cancellationToken)
        {
            while (true)
            {
                Task<string> fetching;
                var started = false;
                lock (_gate)
                {
                    if (_current is not null) return _current;
                    if (_fetching is null)
                    {
                        started = true;
                        // It cannot finish, and clear the field, before the field is set: it needs this lock to.
                        fetching = _fetching = RunAsync(cancellationToken);
                    }
                    else
                    {
                        fetching = _fetching;
                    }
                }

                try
                {
                    return await Shared(fetching, cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (!started && !cancellationToken.IsCancellationRequested)
                {
                    // The fetch belonged to another call, which was cancelled. This one was not, so it asks again.
                }
            }
        }

        private async Task<string> RunAsync(CancellationToken cancellationToken)
        {
            try
            {
                // Off the caller's stack, so a provider that throws at once fails this task like
                // one that fails later, and a slow synchronous start is not run under the lock.
                await Task.Yield();
                var key = Checked(await _provider!(cancellationToken).ConfigureAwait(false));
                lock (_gate) _current = key;
                return key;
            }
            finally
            {
                // A failed fetch is not kept: the next call asks again.
                lock (_gate) _fetching = null;
            }
        }

        // Waits for a fetch others may share, for no longer than this caller is willing to.
        private static async Task<string> Shared(Task<string> fetching, CancellationToken cancellationToken)
        {
            if (!fetching.IsCompleted && cancellationToken.CanBeCanceled)
            {
                var cancelled = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
                using (cancellationToken.Register(() => cancelled.TrySetCanceled(cancellationToken)))
                {
                    await (await Task.WhenAny(fetching, cancelled.Task).ConfigureAwait(false)).ConfigureAwait(false);
                }
            }
            return await fetching.ConfigureAwait(false);
        }

        /// <summary>A publishable key as given or fetched, or the reason it cannot be one. The key is never in the message.</summary>
        internal static string Checked(string? key)
        {
            if (string.IsNullOrEmpty(key))
            {
                throw DetoxifyException.Configuration("The publishable key must be a string (dtxp_…).");
            }
            if (key!.StartsWith(ApiKeyPrefix, StringComparison.Ordinal))
            {
                throw DetoxifyException.Configuration(
                    "That is an API key, not a publishable key. An API key must never reach a browser or device: "
                    + "have your server mint a publishable key (CreatePublishableKeyAsync) and send that.");
            }
            return key;
        }
    }
}
