using System.Text.RegularExpressions;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace DetoxifySh.Tests;

public sealed class ClientTests
{
    [Fact]
    public void DefaultsToProductionAndTrimsATrailingSlash()
    {
        using var production = new DetoxifyClient(new DetoxifyOptions { ApiKey = null });
        using var custom = new DetoxifyClient(new DetoxifyOptions { ApiKey = null, BaseUrl = "https://api.example.test/" });
        Assert.Equal("https://api.detoxify.sh/v1/analyze", production.Endpoint.ToString());
        Assert.Equal("https://api.example.test/v1/analyze", custom.Endpoint.ToString());
    }

    [Fact]
    public void NeverShowsItsKey()
    {
        var options = new DetoxifyOptions { ApiKey = "dtx_secret" };
        using var client = new DetoxifyClient(options);
        Assert.DoesNotContain("dtx_secret", client.ToString());
        Assert.DoesNotContain("dtx_secret", options.ToString());
    }

    [Fact]
    public async Task RefusesNull()
    {
        using var client = new DetoxifyClient(new DetoxifyOptions { ApiKey = null });
        await Assert.ThrowsAsync<ArgumentNullException>(() => client.AnalyzeAsync(null!));
    }

    [Fact]
    public async Task PassesTheCallersCancellationThroughWithoutRetrying()
    {
        using var cancel = new CancellationTokenSource();
        cancel.Cancel();
        using var client = new DetoxifyClient(new DetoxifyOptions { ApiKey = null, BaseUrl = "http://127.0.0.1:9" });
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => client.AnalyzeAsync("hi", cancel.Token));
    }

    [Fact]
    public void AddDetoxifyBindsConfigurationAndResolvesBothTypes()
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["Detoxify:ApiKey"] = "dtx_configured",
                ["Detoxify:BaseUrl"] = "https://api.example.test",
                ["Detoxify:Timeout"] = "00:00:05",
                ["Detoxify:MaxRetries"] = "4",
            })
            .Build();
        var services = new ServiceCollection();
        services.AddDetoxify(configuration.GetSection("Detoxify"));
        using var provider = services.BuildServiceProvider();

        var client = provider.GetRequiredService<DetoxifyClient>();
        Assert.Equal("https://api.example.test/v1/analyze", client.Endpoint.ToString());
        Assert.IsType<DetoxifyClient>(provider.GetRequiredService<IDetoxifyClient>());
    }

    [Fact]
    public void AddDetoxifyTakesAConfigureAction()
    {
        var services = new ServiceCollection();
        services.AddDetoxify(options => options.BaseUrl = "https://api.other.example.test/");
        using var provider = services.BuildServiceProvider();
        Assert.Equal("https://api.other.example.test/v1/analyze", provider.GetRequiredService<DetoxifyClient>().Endpoint.ToString());
    }

    [Fact]
    public void TheVersionIsTheOneEverythingElseSays()
    {
        var shared = File.ReadAllText(Path.Combine(ConformanceServer.Directory, "..", "VERSION")).Trim();
        var project = File.ReadAllText(Path.Combine(ConformanceServer.Directory, "..", "dotnet", "src", "DetoxifySh", "DetoxifySh.csproj"));
        // Read into a local because the constant is what is under test here, and xUnit2000
        // takes any constant for the expected value: swapped, a failure would read backwards.
        var version = DetoxifyClient.Version;
        Assert.Equal(shared, version);
        Assert.Equal(shared, Regex.Match(project, "<Version>([^<]+)</Version>").Groups[1].Value);
    }
}
