using System.Net;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>Answers each request with what a function makes of it, and keeps the headers it was sent.</summary>
internal sealed class Answering : HttpMessageHandler
{
    public const string Ok =
        "{\"model\":\"original\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,\"obscene\":0.1,"
        + "\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1}}";

    public const string Expired = "{\"error\":{\"code\":\"publishable_key_expired\",\"message\":\"Expired.\"}}";

    private readonly Func<string?, bool> _expired;

    /// <summary>Answers 200, or 401 <c>publishable_key_expired</c> to an Authorization header the function picks out.</summary>
    public Answering(Func<string?, bool>? expired = null) => _expired = expired ?? (_ => false);

    public List<string?> Authorizations { get; } = new();

    public List<string?> Proofs { get; } = new();

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var authorization = request.Headers.Authorization?.ToString();
        lock (Authorizations)
        {
            Authorizations.Add(authorization);
            Proofs.Add(request.Headers.TryGetValues("DPoP", out var proofs) ? proofs.Single() : null);
        }
        var expired = _expired(authorization);
        return Task.FromResult(new HttpResponseMessage(expired ? HttpStatusCode.Unauthorized : HttpStatusCode.OK)
        {
            Content = new StringContent(expired ? Expired : Ok, Encoding.UTF8, "application/json"),
        });
    }
}

public sealed class ClientModeTests
{
    private static DetoxifyClient Client(Answering handler, Action<DetoxifyOptions> configure)
    {
        var options = new DetoxifyOptions { Mode = DetoxifyMode.Client, Cache = null };
        configure(options);
        return new DetoxifyClient(new HttpClient(handler), options);
    }

    private static DetoxifyException Refused(Func<object> make) => Assert.Throws<DetoxifyException>(make);

    [Fact]
    public void ServerIsTheDefault()
    {
        using var client = new DetoxifyClient(new DetoxifyOptions { ApiKey = "dtx_k" });
        Assert.Equal(DetoxifyMode.Server, client.Mode);
    }

    [Fact]
    public void RefusesAnApiKey()
    {
        var error = Refused(() => new DetoxifyClient(new DetoxifyOptions { Mode = DetoxifyMode.Client, ApiKey = "dtx_secret" }));
        Assert.Equal("invalid_configuration", error.Code);
        Assert.Null(error.Status);
    }

    [Fact]
    public void RefusesAModeItDoesNotKnow() =>
        Assert.Equal("invalid_configuration", Refused(() => new DetoxifyClient(new DetoxifyOptions { Mode = (DetoxifyMode)7, ApiKey = null })).Code);

    [Fact]
    public void ServerModeRefusesWhatIsForClientMode()
    {
        using var device = DeviceKey.Create();
        foreach (var options in new[]
        {
            new DetoxifyOptions { Mode = DetoxifyMode.Server, ApiKey = "dtx_k", PublishableKey = "dtxp_k" },
            new DetoxifyOptions { Mode = DetoxifyMode.Server, ApiKey = "dtx_k", PublishableKeyProvider = _ => Task.FromResult("dtxp_k") },
            new DetoxifyOptions { Mode = DetoxifyMode.Server, ApiKey = "dtx_k", DeviceKey = device },
            new DetoxifyOptions { Mode = DetoxifyMode.Server, ApiKey = null, PublishableKey = "dtxp_k" },
        })
        {
            Assert.Equal("invalid_configuration", Refused(() => new DetoxifyClient(options)).Code);
        }
    }

    [Fact]
    public void APublishableKeyMeansClientMode()
    {
        using var device = DeviceKey.Create();
        foreach (var options in new[]
        {
            new DetoxifyOptions { PublishableKey = "dtxp_k" },
            new DetoxifyOptions { PublishableKeyProvider = _ => Task.FromResult("dtxp_k") },
            new DetoxifyOptions { DeviceKey = device },
        })
        {
            using var client = new DetoxifyClient(options);
            Assert.Equal(DetoxifyMode.Client, client.Mode);
            Assert.Null(options.Mode);
        }
    }

    [Fact]
    public void APublishableKeyBesideAnApiKeyIsClientModeAndSoRefused()
    {
        var error = Refused(() => new DetoxifyClient(new DetoxifyOptions { ApiKey = "dtx_secret_value", PublishableKey = "dtxp_k" }));
        Assert.Equal("invalid_configuration", error.Code);
        Assert.DoesNotContain("secret_value", error.ToString());
    }

    [Fact]
    public void NeverPutsARefusedKeyInTheError()
    {
        foreach (var options in new[]
        {
            new DetoxifyOptions { Mode = DetoxifyMode.Client, ApiKey = "dtx_secret_value" },
            new DetoxifyOptions { Mode = DetoxifyMode.Client, PublishableKey = "dtx_secret_value" },
            new DetoxifyOptions { ApiKey = "dtxp_secret_value" },
        })
        {
            Assert.DoesNotContain("secret_value", Refused(() => new DetoxifyClient(options)).ToString());
            Assert.DoesNotContain("secret_value", options.ToString());
        }
    }

    [Fact]
    public async Task FetchesAKeyOnceForCallsMadeTogetherAndKeepsItForLaterOnes()
    {
        var fetches = 0;
        var handler = new Answering();
        using var client = Client(handler, options => options.PublishableKeyProvider = async _ =>
        {
            var fetch = Interlocked.Increment(ref fetches);
            await Task.Delay(20);
            return $"dtxp_{fetch}";
        });

        await Task.WhenAll(client.AnalyzeAsync("a"), client.AnalyzeAsync("b"), client.AnalyzeAsync("c"));
        await client.AnalyzeAsync("d");

        Assert.Equal(1, fetches);
        Assert.Equal(Enumerable.Repeat("Bearer dtxp_1", 4), handler.Authorizations);
    }

    [Fact]
    public async Task ReplacesAnExpiredKeyOnceForCallsThatFindItExpiredTogether()
    {
        var fetches = 0;
        var handler = new Answering(authorization => authorization == "Bearer dtxp_1");
        using var client = Client(handler, options => options.PublishableKeyProvider = _ => Task.FromResult($"dtxp_{Interlocked.Increment(ref fetches)}"));

        await Task.WhenAll(client.AnalyzeAsync("a"), client.AnalyzeAsync("b"), client.AnalyzeAsync("c"));

        Assert.Equal(2, fetches);
    }

    [Fact]
    public async Task StartsWithAKeyItWasGivenAndFetchesOnlyWhenThatExpires()
    {
        var fetches = 0;
        var handler = new Answering(authorization => authorization == "Bearer dtxp_given");
        using var client = Client(handler, options =>
        {
            options.PublishableKey = "dtxp_given";
            options.PublishableKeyProvider = _ => Task.FromResult($"dtxp_{Interlocked.Increment(ref fetches)}");
        });

        await client.AnalyzeAsync("a");

        Assert.Equal(1, fetches);
        Assert.Equal(new[] { "Bearer dtxp_given", "Bearer dtxp_1" }, handler.Authorizations);
    }

    [Fact]
    public async Task RefusesAnApiKeyItsProviderReturnsWithoutSendingIt()
    {
        var handler = new Answering();
        using var client = Client(handler, options => options.PublishableKeyProvider = _ => Task.FromResult("dtx_leaked_from_the_server"));

        var error = await Assert.ThrowsAsync<DetoxifyException>(() => client.AnalyzeAsync("hi"));

        Assert.Equal("invalid_configuration", error.Code);
        Assert.DoesNotContain("leaked", error.ToString());
        Assert.Empty(handler.Authorizations);
    }

    [Fact]
    public async Task PassesOnWhatItsProviderThrowsAndAsksAgainNextTime()
    {
        var fail = true;
        using var client = Client(new Answering(), options => options.PublishableKeyProvider = _ =>
            fail ? throw new InvalidOperationException("your server said no") : Task.FromResult("dtxp_ok"));

        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => client.AnalyzeAsync("hi"));
        Assert.Equal("your server said no", error.Message);
        fail = false;
        Assert.NotNull(await client.AnalyzeAsync("hi"));
    }

    [Fact]
    public async Task ACallWhoseSharedFetchAnotherCallCancelledAsksAgain()
    {
        var fetches = 0;
        var started = new TaskCompletionSource();
        using var client = Client(new Answering(), options => options.PublishableKeyProvider = async cancellationToken =>
        {
            var fetch = Interlocked.Increment(ref fetches);
            started.TrySetResult();
            // The first fetch lasts until its caller gives up; the second answers.
            if (fetch == 1) await Task.Delay(Timeout.Infinite, cancellationToken);
            return $"dtxp_{fetch}";
        });
        using var cancel = new CancellationTokenSource();

        var first = client.AnalyzeAsync("a", cancel.Token);
        await started.Task;
        var second = client.AnalyzeAsync("b");
        cancel.Cancel();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first);
        Assert.NotNull(await second);
        Assert.Equal(2, fetches);
    }

    [Fact]
    public async Task RaisesAnExpiredFixedKeyAsAnAuthenticationException()
    {
        using var client = Client(new Answering(_ => true), options => options.PublishableKey = "dtxp_fixed");
        var error = await Assert.ThrowsAsync<AuthenticationException>(() => client.AnalyzeAsync("hi"));
        Assert.Equal("publishable_key_expired", error.Code);
    }

    [Fact]
    public async Task CannotMint()
    {
        using var client = Client(new Answering(), options => options.PublishableKey = "dtxp_k");
        var error = await Assert.ThrowsAsync<DetoxifyException>(() => client.CreatePublishableKeyAsync());
        Assert.Equal("invalid_configuration", error.Code);
    }

    [Fact]
    public void APublishableKeyNamesItselfByItsIdOnly()
    {
        var key = new PublishableKey("pk_1", "dtxp_secret_value", "2030-01-01T00:00:00.000Z");
        Assert.Contains("pk_1", key.ToString());
        Assert.DoesNotContain("secret_value", key.ToString());
    }

    [Fact]
    public async Task ClientsFromAddDetoxifyShareOneFetchedKey()
    {
        var fetches = 0;
        var handler = new Answering();
        var services = new ServiceCollection();
        services
            .AddDetoxify(options =>
            {
                options.Mode = DetoxifyMode.Client;
                options.Cache = null;
                options.PublishableKeyProvider = _ => Task.FromResult($"dtxp_{Interlocked.Increment(ref fetches)}");
            })
            .ConfigurePrimaryHttpMessageHandler(() => handler);
        using var provider = services.BuildServiceProvider();

        var first = provider.GetRequiredService<IDetoxifyClient>();
        var second = provider.GetRequiredService<IDetoxifyClient>();
        Assert.NotSame(first, second);
        await first.AnalyzeAsync("a");
        await second.AnalyzeAsync("b");

        Assert.Equal(1, fetches);
        Assert.Equal(new[] { "Bearer dtxp_1", "Bearer dtxp_1" }, handler.Authorizations);
    }

    [Fact]
    public void AddDetoxifyBindsTheModeAndRefusesAnApiKeyWithIt()
    {
        ServiceProvider Provider(params (string Name, string Value)[] settings)
        {
            var configuration = new ConfigurationBuilder()
                .AddInMemoryCollection(settings.ToDictionary(setting => $"Detoxify:{setting.Name}", setting => (string?)setting.Value))
                .Build();
            var services = new ServiceCollection();
            services.AddDetoxify(configuration.GetSection("Detoxify"));
            return services.BuildServiceProvider();
        }

        using var bound = Provider(("Mode", "Client"), ("PublishableKey", "dtxp_configured"));
        Assert.Equal(DetoxifyMode.Client, bound.GetRequiredService<DetoxifyClient>().Mode);

        using var inferred = Provider(("PublishableKey", "dtxp_configured"));
        Assert.Equal(DetoxifyMode.Client, inferred.GetRequiredService<DetoxifyClient>().Mode);

        using var mistaken = Provider(("Mode", "Client"), ("ApiKey", "dtx_configured"));
        Assert.Equal("invalid_configuration", Refused(() => mistaken.GetRequiredService<DetoxifyClient>()).Code);
    }
}

/// <summary>What the client does with DETOXIFY_API_KEY, which is the whole process's to set.</summary>
[Collection(EnvironmentCollection.Name)]
public sealed class EnvironmentKeyTests
{
    private static async Task WithKey(string key, Func<Task> run)
    {
        var saved = Environment.GetEnvironmentVariable("DETOXIFY_API_KEY");
        Environment.SetEnvironmentVariable("DETOXIFY_API_KEY", key);
        try
        {
            await run();
        }
        finally
        {
            Environment.SetEnvironmentVariable("DETOXIFY_API_KEY", saved);
        }
    }

    [Fact]
    public Task ServerModeUsesIt() => WithKey("dtx_from_env", async () =>
    {
        var handler = new Answering();
        using var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions());
        await client.AnalyzeAsync("hi");
        Assert.Equal(new[] { "Bearer dtx_from_env" }, handler.Authorizations);
    });

    [Fact]
    public Task ClientModeNeverReadsIt() => WithKey("dtx_from_env", async () =>
    {
        var handler = new Answering();
        var options = new DetoxifyOptions { Mode = DetoxifyMode.Client };
        Assert.Null(options.ApiKey);
        using var client = new DetoxifyClient(new HttpClient(handler), options);
        await client.AnalyzeAsync("hi");
        Assert.Equal(new string?[] { null }, handler.Authorizations);
    });

    [Fact]
    public Task APublishableKeyMeansItIsNeverRead() => WithKey("dtx_from_env", async () =>
    {
        var handler = new Answering();
        var options = new DetoxifyOptions { PublishableKey = "dtxp_given", Cache = null };
        Assert.Null(options.ApiKey);
        using var client = new DetoxifyClient(new HttpClient(handler), options);
        await client.AnalyzeAsync("hi");
        Assert.Equal(new[] { "Bearer dtxp_given" }, handler.Authorizations);
    });

    [Fact]
    public Task ServerModeRefusesAPublishableKeyFoundThere() => WithKey("dtxp_misplaced", () =>
    {
        var error = Assert.Throws<DetoxifyException>(() => new DetoxifyClient(new DetoxifyOptions()));
        Assert.Equal("invalid_configuration", error.Code);
        Assert.DoesNotContain("misplaced", error.ToString());
        return Task.CompletedTask;
    });
}

public sealed class DeviceKeyTests
{
    private static byte[] Decoded(string base64Url)
    {
        var padded = base64Url.Replace('-', '+').Replace('_', '/');
        return Convert.FromBase64String(padded.PadRight(padded.Length + (4 - padded.Length % 4) % 4, '='));
    }

    [Fact]
    public void HasAThumbprintThatAKeyOfYourOwnKeeps()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        using var device = new DeviceKey(key);
        using var again = new DeviceKey(key);
        using var other = DeviceKey.Create();

        Assert.Matches("^[A-Za-z0-9_-]{43}$", device.Thumbprint);
        Assert.Equal(device.Thumbprint, again.Thumbprint);
        Assert.NotEqual(device.Thumbprint, other.Thumbprint);

        // RFC 7638, worked out here from the key's own coordinates.
        var point = key.ExportParameters(false).Q;
        string Encoded(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');
        var json = $"{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{Encoded(point.X!)}\",\"y\":\"{Encoded(point.Y!)}\"}}";
        Assert.Equal(Encoded(SHA256.HashData(Encoding.UTF8.GetBytes(json))), device.Thumbprint);
    }

    [Fact]
    public void LeavesAKeyOfYourOwnUndisposed()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        new DeviceKey(key).Dispose();
        Assert.Equal(64, key.SignData(new byte[] { 1 }, HashAlgorithmName.SHA256).Length);
    }

    [Fact]
    public void IsRefusedIfItIsNotAP256Key()
    {
        using var other = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        Assert.Contains("P-256", Assert.Throws<ArgumentException>(() => new DeviceKey(other)).Message);
    }

    [Fact]
    public async Task SignsEveryRequestWithAProofThePublicKeyVerifies()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        using var device = new DeviceKey(key);
        var handler = new Answering();
        using var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions
        {
            Mode = DetoxifyMode.Client,
            BaseUrl = "https://api.example.test",
            PublishableKey = "dtxp_k",
            DeviceKey = device,
            Cache = null,
        });

        await client.AnalyzeAsync("a");
        await client.AnalyzeAsync("b");

        Assert.Equal(2, handler.Proofs.Distinct().Count());
        foreach (var proof in handler.Proofs)
        {
            var parts = proof!.Split('.');
            Assert.Equal(3, parts.Length);
            var signature = Decoded(parts[2]);
            Assert.Equal(64, signature.Length);
            Assert.True(key.VerifyData(Encoding.ASCII.GetBytes($"{parts[0]}.{parts[1]}"), signature, HashAlgorithmName.SHA256));
            Assert.Contains("\"htu\":\"https://api.example.test/v1/analyze\"", Encoding.UTF8.GetString(Decoded(parts[1])));
        }
    }

    [Fact]
    public async Task SignsNothingWithoutAPublishableKey()
    {
        using var device = DeviceKey.Create();
        var handler = new Answering();
        using var client = new DetoxifyClient(new HttpClient(handler), new DetoxifyOptions { Mode = DetoxifyMode.Client, DeviceKey = device });

        await client.AnalyzeAsync("hi");

        Assert.Equal(new string?[] { null }, handler.Proofs);
    }
}
