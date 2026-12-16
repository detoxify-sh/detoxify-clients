using System;
using DetoxifySh;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;

// In this namespace, as Microsoft's own AddXxx extensions are, so it needs no `using`.
namespace Microsoft.Extensions.DependencyInjection
{
    /// <summary>Registers <see cref="DetoxifyClient"/> with ASP.NET Core and other hosts.</summary>
    public static class DetoxifyServiceCollectionExtensions
    {
        /// <summary>
        /// Registers <see cref="DetoxifyClient"/> and <see cref="IDetoxifyClient"/> as a typed client of
        /// <c>IHttpClientFactory</c>, so connections are pooled and recycled for you. The returned
        /// builder adds handlers or a proxy of your own.
        /// </summary>
        /// <example>
        /// <code>
        /// builder.Services.AddDetoxify(options => options.ApiKey = builder.Configuration["Detoxify:ApiKey"]);
        /// </code>
        /// </example>
        public static IHttpClientBuilder AddDetoxify(this IServiceCollection services, Action<DetoxifyOptions>? configure = null)
        {
            var options = services.AddOptions<DetoxifyOptions>();
            if (configure is not null) options.Configure(configure);
            return Register(services);
        }

        /// <summary>
        /// The same, with settings bound from a configuration section: <c>ApiKey</c>, <c>BaseUrl</c>,
        /// <c>Timeout</c> (as <c>00:00:30</c>), <c>MaxRetries</c>, <c>SplitLongTexts</c>,
        /// <c>Cache:MaxSize</c> and <c>Cache:MaxAge</c> (as <c>06:00:00</c>), <c>CacheTimeout</c>
        /// (as <c>00:00:00.250</c>), and <c>PublishableKey</c>
        /// (which means client mode) or <c>Mode</c> (<c>Server</c> or <c>Client</c>).
        /// </summary>
        /// <example>
        /// <code>
        /// builder.Services.AddDetoxify(builder.Configuration.GetSection("Detoxify"));
        /// </code>
        /// </example>
        public static IHttpClientBuilder AddDetoxify(this IServiceCollection services, IConfiguration configuration)
        {
            services.AddOptions<DetoxifyOptions>().Bind(configuration);
            return Register(services);
        }

        private static IHttpClientBuilder Register(IServiceCollection services)
        {
            // Typed clients are made per use, so the results they keep live in a singleton they share.
            // A store may come from the options, or be a service (one that needs the container to be made).
            services.TryAddSingleton(provider =>
            {
                var options = provider.GetRequiredService<IOptions<DetoxifyOptions>>().Value;
                return new DetoxifyResultCache(options.Cache, options.CacheStore ?? provider.GetService<IDetoxifyCacheStore>());
            });
            // The same goes for a publishable key: one fetched, not one for each use.
            services.TryAddSingleton(provider =>
                new DetoxifyPublishableKeys(provider.GetRequiredService<IOptions<DetoxifyOptions>>().Value));
            var builder = services.AddHttpClient<DetoxifyClient>(http => http.Timeout = System.Threading.Timeout.InfiniteTimeSpan);
            services.AddTransient<IDetoxifyClient>(provider => provider.GetRequiredService<DetoxifyClient>());
            return builder;
        }
    }
}
