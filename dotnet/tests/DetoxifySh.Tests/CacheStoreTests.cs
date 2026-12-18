using System.Collections.Concurrent;
using System.Data;
using System.Data.Common;
using System.Diagnostics;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace DetoxifySh.Tests;

/// <summary>
/// A cache store in place of memory: what conformance/cache.json says every client does, the two
/// adapters, and (where a variable names one) a real Redis, PostgreSQL and MariaDB.
/// </summary>
public sealed class CacheStoreTests
{
    private static readonly JsonElement Spec =
        JsonDocument.Parse(File.ReadAllText(Path.Combine(ConformanceServer.Directory, "cache.json"))).RootElement;

    private const string BaseUrl = "https://api.example.test";

    private const string Ok =
        "{\"model\":\"original\",\"scores\":{\"toxicity\":0.9,\"severe_toxicity\":0.1,\"obscene\":0.8,"
        + "\"threat\":0.01,\"insult\":0.7,\"identity_attack\":0.02}}";

    private const string Invalid = "{\"error\":{\"code\":\"invalid_request\",\"message\":\"No.\"}}";

    /// <summary>Answers with the given statuses in turn, the last repeating, and counts the calls.</summary>
    private sealed class Api : HttpMessageHandler
    {
        private readonly HttpStatusCode[] _statuses;
        private int _calls;

        public Api(params HttpStatusCode[] statuses) => _statuses = statuses.Length > 0 ? statuses : new[] { HttpStatusCode.OK };

        public int Calls => _calls;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var status = _statuses[Math.Min(Interlocked.Increment(ref _calls), _statuses.Length) - 1];
            return Task.FromResult(new HttpResponseMessage(status)
            {
                Content = new StringContent(status == HttpStatusCode.OK ? Ok : Invalid, Encoding.UTF8, "application/json"),
            });
        }
    }

    /// <summary>Answers each request's body with what it is told to.</summary>
    private sealed class Answering : HttpMessageHandler
    {
        private readonly Func<string, string> _answer;

        public Answering(Func<string, string> answer) => _answer = answer;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = await request.Content!.ReadAsStringAsync(cancellationToken);
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(_answer(body), Encoding.UTF8, "application/json") };
        }
    }

    /// <summary>A store in a dictionary, which remembers the lifetimes it was given.</summary>
    private class MemoryStore : IDetoxifyCacheStore
    {
        public ConcurrentDictionary<string, string> Values { get; } = new();

        public List<TimeSpan> Lifetimes { get; } = new();

        public virtual ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken) =>
            new(Values.TryGetValue(key, out var value) ? value : null);

        public virtual ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken)
        {
            Values[key] = value;
            lock (Lifetimes) Lifetimes.Add(timeToLive);
            return default;
        }
    }

    /// <summary>A store whose every call does what it is told to.</summary>
    private sealed class BrokenStore : IDetoxifyCacheStore
    {
        private readonly Func<CancellationToken, Task> _each;

        public BrokenStore(Func<CancellationToken, Task> each) => _each = each;

        public async ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken)
        {
            await _each(cancellationToken);
            return null;
        }

        public async ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken) =>
            await _each(cancellationToken);
    }

    private static DetoxifyClient Client(Api api, IDetoxifyCacheStore store, Action<DetoxifyOptions>? configure = null)
    {
        var options = new DetoxifyOptions { ApiKey = null, BaseUrl = BaseUrl, CacheStore = store };
        configure?.Invoke(options);
        return new DetoxifyClient(new HttpClient(api), options);
    }

    private static AnalyzeResult ResultOf(JsonElement json)
    {
        var scores = json.GetProperty("scores");
        // A score the result does not list is absent: null.
        double? Score(string name) => scores.TryGetProperty(name, out var score) ? score.GetDouble() : null;
        return new AnalyzeResult(json.GetProperty("model").GetString()!, new Scores(
            scores.GetProperty("toxicity").GetDouble(), Score("severe_toxicity"), Score("obscene"), Score("threat"), Score("insult"), Score("identity_attack"), Score("sexual_explicit")));
    }

    private static void AssertSame(AnalyzeResult expected, AnalyzeResult? actual)
    {
        Assert.Equal(expected.Model, actual?.Model);
        Assert.Equal(expected.Scores, actual?.Scores);
    }

    // ---- The shared vectors ----

    [Fact]
    public void MakesTheKeysEveryClientMakes()
    {
        var keys = Spec.GetProperty("keys").EnumerateArray().ToList();
        Assert.NotEmpty(keys);
        foreach (var entry in keys)
        {
            var baseUrl = entry.GetProperty("baseUrl").GetString()!;
            var text = entry.GetProperty("text").GetString()!;
            Assert.Equal(entry.GetProperty("key").GetString(), CacheCodec.Key(baseUrl, text));
            // The address without the slashes at its end.
            Assert.Equal(entry.GetProperty("key").GetString(), CacheCodec.Key(baseUrl + "//", text));
        }
    }

    [Fact]
    public void MakesTheKeysOfARequestThatNamesAModel()
    {
        Assert.Equal(CacheCodec.KeyPrefix, Spec.GetProperty("keyPrefix").GetString());
        Assert.Equal(CacheCodec.ModelKeyPrefix, Spec.GetProperty("modelKeyPrefix").GetString());
        var keys = Spec.GetProperty("modelKeys").EnumerateArray().ToList();
        Assert.NotEmpty(keys);
        foreach (var entry in keys)
        {
            var baseUrl = entry.GetProperty("baseUrl").GetString()!;
            var model = entry.GetProperty("model").GetString()!;
            var text = entry.GetProperty("text").GetString()!;
            Assert.Equal(entry.GetProperty("key").GetString(), CacheCodec.Key(baseUrl, text, model));
            Assert.Equal(entry.GetProperty("key").GetString(), CacheCodec.Key(baseUrl + "//", text, model));
        }
    }

    [Fact]
    public async Task KeepsANamedModelsResultsUnderKeysOfTheirOwnAndNoModelsWhereTheyWere()
    {
        const string OneScore = "{\"model\":\"textdetox\",\"scores\":{\"toxicity\":0.9}}";
        var store = new MemoryStore();
        var bodies = new List<string>();
        var api = new Answering(body =>
        {
            lock (bodies) bodies.Add(body);
            return body.Contains("\"model\":\"textdetox\"") ? OneScore : Ok;
        });
        using var client = new DetoxifyClient(new HttpClient(api), new DetoxifyOptions { ApiKey = null, BaseUrl = BaseUrl, CacheStore = store });

        // Each twice: the second is answered by the store, one entry each.
        for (var round = 0; round < 2; round++)
        {
            Assert.Equal("original", (await client.AnalyzeAsync("hello")).Model);
            var named = await client.AnalyzeAsync("hello", new AnalyzeOptions { Model = "textdetox" });
            Assert.Equal("textdetox", named.Model);
            Assert.Equal(new Scores(0.9), named.Scores);
        }

        Assert.Equal(new[] { "{\"text\":\"hello\"}", "{\"text\":\"hello\",\"model\":\"textdetox\"}" }, bodies);
        Assert.Equal(2, store.Values.Count);
        Assert.Equal(Ok, store.Values[CacheCodec.Key(BaseUrl, "hello")]);
        Assert.Equal(OneScore, store.Values[CacheCodec.Key(BaseUrl, "hello", "textdetox")]);
        Assert.StartsWith(Spec.GetProperty("keyPrefix").GetString()!, CacheCodec.Key(BaseUrl, "hello"));
        Assert.StartsWith(Spec.GetProperty("modelKeyPrefix").GetString()!, CacheCodec.Key(BaseUrl, "hello", "textdetox"));
    }

    [Fact]
    public async Task KeepsAResultUnderTheSharedKeyForSixHours()
    {
        Assert.Equal(21600, Spec.GetProperty("ttlSeconds").GetInt32());
        foreach (var entry in Spec.GetProperty("keys").EnumerateArray())
        {
            var store = new MemoryStore();
            var options = new DetoxifyOptions { ApiKey = null, BaseUrl = entry.GetProperty("baseUrl").GetString()! + "/", CacheStore = store, SplitLongTexts = false };
            using var client = new DetoxifyClient(new HttpClient(new Api()), options);
            await client.AnalyzeAsync(entry.GetProperty("text").GetString()!);
            Assert.Equal(new[] { entry.GetProperty("key").GetString()! }, store.Values.Keys);
            Assert.Equal(Ok, store.Values.Values.Single());
            Assert.Equal(new[] { TimeSpan.FromSeconds(21600) }, store.Lifetimes);
        }
    }

    [Fact]
    public async Task ReadsTheValuesEveryClientWrites()
    {
        var values = Spec.GetProperty("values").EnumerateArray().ToList();
        Assert.NotEmpty(values);
        foreach (var entry in values)
        {
            var value = entry.GetProperty("value").GetString()!;
            var expected = ResultOf(entry.GetProperty("result"));
            AssertSame(expected, CacheCodec.Decode(value));

            var store = new MemoryStore();
            store.Values[CacheCodec.Key(BaseUrl, "hello")] = value;
            var api = new Api();
            AssertSame(expected, await Client(api, store).AnalyzeAsync("hello"));
            Assert.Equal(0, api.Calls);
        }
        // Written compactly, as the first of them is.
        var first = values[0].GetProperty("value").GetString()!;
        Assert.Equal(first, CacheCodec.Encode(CacheCodec.Decode(first)!));
        // Only the scores a result has are written, in the API's order.
        Assert.Equal("{\"model\":\"textdetox\",\"scores\":{\"toxicity\":0.9}}", CacheCodec.Encode(new AnalyzeResult("textdetox", new Scores(0.9))));
        Assert.Equal(
            "{\"model\":\"a-later-model\",\"scores\":{\"toxicity\":0.9,\"insult\":0.7}}",
            CacheCodec.Encode(new AnalyzeResult("a-later-model", new Scores(0.9, insult: 0.7))));
        foreach (var entry in values)
        {
            var written = CacheCodec.Encode(ResultOf(entry.GetProperty("result")));
            AssertSame(ResultOf(entry.GetProperty("result")), CacheCodec.Decode(written));
        }
    }

    [Fact]
    public async Task TakesAValueThatIsNotAResultAsAMissAndReplacesIt()
    {
        var invalid = Spec.GetProperty("invalidValues").EnumerateArray().Select(value => value.GetString()!).ToList();
        Assert.NotEmpty(invalid);
        foreach (var value in invalid)
        {
            Assert.Null(CacheCodec.Decode(value));

            var store = new MemoryStore();
            var key = CacheCodec.Key(BaseUrl, "hello");
            store.Values[key] = value;
            var api = new Api();
            var failures = 0;
            await Client(api, store, options => options.OnCacheError = (_, _) => failures++).AnalyzeAsync("hello");
            Assert.Equal(1, api.Calls);
            Assert.Equal(Ok, store.Values[key]);
            Assert.Equal(0, failures);
        }
    }

    // ---- The client and a store ----

    [Fact]
    public async Task TwoClientsShareAHitAndKeepNothingInMemory()
    {
        var store = new MemoryStore();
        var first = new Api();
        var second = new Api();
        var result = await Client(first, store).AnalyzeAsync("hi");
        var other = Client(second, store);
        AssertSame(result, await other.AnalyzeAsync("hi"));
        Assert.Equal((1, 0), (first.Calls, second.Calls));

        // The store is the only cache: with its value gone, the API is asked again.
        store.Values.Clear();
        await other.AnalyzeAsync("hi");
        Assert.Equal(1, second.Calls);
    }

    [Fact]
    public async Task UsesTheStoreInClientModeAndWithTheMemoryCacheOff()
    {
        var store = new MemoryStore();
        var api = new Api();
        var client = Client(api, store, options =>
        {
            options.PublishableKey = "dtxp_made-up";
            options.Cache = null;
        });
        Assert.Equal(DetoxifyMode.Client, client.Mode);
        await client.AnalyzeAsync("hi");
        await client.AnalyzeAsync("hi");
        Assert.Equal(1, api.Calls);
        // The result, and never the key it was fetched with.
        Assert.Equal(new[] { Ok }, store.Values.Values);
    }

    [Fact]
    public async Task NeverHoldsTheText()
    {
        var store = new MemoryStore();
        await Client(new Api(), store).AnalyzeAsync("a secret sentence");
        var (key, value) = store.Values.Single();
        Assert.Matches("^detoxify:v1:[0-9a-f]{64}$", key);
        Assert.DoesNotContain("secret", key + value);
    }

    [Fact]
    public async Task KeepsEachSegmentOfALongTextUnderItsOwnKey()
    {
        var store = new MemoryStore();
        var api = new Api();
        var text = string.Join(" ", Enumerable.Repeat("A sentence of some words.", 900));
        var segments = Segments.Of(text);
        Assert.True(segments.Count > 1);
        await Client(api, store).AnalyzeAsync(text);
        Assert.Equal(segments.Select(segment => CacheCodec.Key(BaseUrl, segment)).OrderBy(key => key), store.Values.Keys.OrderBy(key => key));
        await Client(api, store).AnalyzeAsync(text);
        Assert.Equal(segments.Count, api.Calls);
    }

    [Fact]
    public async Task DoesNotKeepAnError()
    {
        var store = new MemoryStore();
        var api = new Api(HttpStatusCode.BadRequest, HttpStatusCode.OK);
        var client = Client(api, store);
        await Assert.ThrowsAsync<InvalidRequestException>(() => client.AnalyzeAsync("hi"));
        Assert.Empty(store.Values);
        await client.AnalyzeAsync("hi");
        await client.AnalyzeAsync("hi");
        Assert.Equal(2, api.Calls);
    }

    [Fact]
    public async Task AStoreThatThrowsNeverFailsACall()
    {
        var thrown = new InvalidOperationException("down");
        var stores = new[]
        {
            new BrokenStore(_ => throw thrown),
            new BrokenStore(async _ =>
            {
                await Task.Yield();
                throw thrown;
            }),
        };
        foreach (var store in stores)
        {
            var heard = new List<(Exception, DetoxifyCacheOperation)>();
            var api = new Api();
            var client = Client(api, store, options => options.OnCacheError = (error, operation) => heard.Add((error, operation)));
            Assert.Equal(0.9, (await client.AnalyzeAsync("hi")).Scores.Toxicity);
            Assert.Equal(1, api.Calls);
            Assert.Equal(new[] { ((Exception)thrown, DetoxifyCacheOperation.Get), (thrown, DetoxifyCacheOperation.Set) }, heard);

            // And with nobody listening.
            await Client(api, store).AnalyzeAsync("hi");
        }
    }

    [Fact]
    public async Task AStoreThatHangsIsGivenUpOn()
    {
        using var release = new ManualResetEventSlim();
        var never = new TaskCompletionSource<bool>();
        var stores = new Dictionary<string, BrokenStore>
        {
            // Ignores the token and never answers.
            ["never answers"] = new(_ => never.Task),
            // Blocks the thread it is called on, as a synchronous driver does.
            ["blocks"] = new(_ =>
            {
                release.Wait();
                return Task.CompletedTask;
            }),
            // Heeds the token.
            ["cancels"] = new(token => Task.Delay(Timeout.Infinite, token)),
        };
        try
        {
            foreach (var (name, store) in stores)
            {
                var heard = new List<(Exception Error, DetoxifyCacheOperation Operation)>();
                var api = new Api();
                var client = Client(api, store, options =>
                {
                    options.CacheTimeout = TimeSpan.FromMilliseconds(40);
                    options.OnCacheError = (error, operation) => heard.Add((error, operation));
                });
                var watch = Stopwatch.StartNew();
                Assert.Equal(0.9, (await client.AnalyzeAsync("hi")).Scores.Toxicity);
                Assert.True(watch.Elapsed < TimeSpan.FromSeconds(5), name);
                Assert.Equal(1, api.Calls);
                Assert.Equal(new[] { DetoxifyCacheOperation.Get, DetoxifyCacheOperation.Set }, heard.Select(entry => entry.Operation));
                Assert.All(heard, entry => Assert.IsType<TimeoutException>(entry.Error));
                Assert.Contains("get took longer than 40 ms", heard[0].Error.Message);
            }
        }
        finally
        {
            release.Set();
        }
    }

    [Fact]
    public async Task AHookThatThrowsDoesNotFailACall()
    {
        var api = new Api();
        var client = Client(api, new BrokenStore(_ => throw new InvalidOperationException("down")), options =>
            options.OnCacheError = (_, _) => throw new InvalidOperationException("the hook"));
        Assert.Equal(0.9, (await client.AnalyzeAsync("hi")).Scores.Toxicity);
    }

    [Fact]
    public async Task ACallCancelledWhileTheStoreIsReadIsCancelled()
    {
        using var cancel = new CancellationTokenSource();
        var api = new Api();
        var failures = 0;
        var client = Client(api, new BrokenStore(token => Task.Delay(Timeout.Infinite, token)), options =>
        {
            options.CacheTimeout = TimeSpan.FromSeconds(30);
            options.OnCacheError = (_, _) => failures++;
        });
        var call = client.AnalyzeAsync("hi", cancel.Token);
        cancel.CancelAfter(20);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => call);
        Assert.Equal((0, 0), (api.Calls, failures));
    }

    [Fact]
    public void TheTimeLimitIs250MsUnlessSetAndMustBeMoreThanZero()
    {
        Assert.Equal(Spec.GetProperty("timeoutMs").GetInt32(), new DetoxifyOptions().CacheTimeout.TotalMilliseconds);
        Assert.Equal("detoxify:v1:", Spec.GetProperty("keyPrefix").GetString());
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            new DetoxifyClient(new DetoxifyOptions { ApiKey = null, CacheTimeout = TimeSpan.Zero }));
    }

    // ---- AddDetoxify ----

    private static ServiceProvider Provider(Api api, Action<IServiceCollection> register, Action<DetoxifyOptions>? configure = null)
    {
        var services = new ServiceCollection();
        register(services);
        services.AddDetoxify(options =>
        {
            options.ApiKey = null;
            options.BaseUrl = BaseUrl;
            configure?.Invoke(options);
        }).ConfigurePrimaryHttpMessageHandler(() => api);
        return services.BuildServiceProvider();
    }

    [Fact]
    public async Task AddDetoxifyTakesAStoreFromItsOptionsOrFromTheContainer()
    {
        var fromOptions = new MemoryStore();
        var fromServices = new MemoryStore();
        var cases = new (ServiceProvider Provider, MemoryStore Used)[]
        {
            (Provider(new Api(), _ => { }, options => options.CacheStore = fromOptions), fromOptions),
            (Provider(new Api(), services => services.AddSingleton<IDetoxifyCacheStore>(fromServices)), fromServices),
            // The options win.
            (Provider(new Api(), services => services.AddSingleton<IDetoxifyCacheStore>(fromServices), options => options.CacheStore = fromOptions), fromOptions),
        };
        foreach (var (provider, used) in cases)
        {
            used.Values.Clear();
            using (provider)
            {
                await provider.GetRequiredService<DetoxifyClient>().AnalyzeAsync("hi");
                await provider.GetRequiredService<IDetoxifyClient>().AnalyzeAsync("hi");
            }
            Assert.Equal(new[] { CacheCodec.Key(BaseUrl, "hi") }, used.Values.Keys);
        }
    }

    [Fact]
    public void AddDetoxifyBindsTheTimeLimitFromConfiguration()
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?> { ["Detoxify:CacheTimeout"] = "00:00:00.100" })
            .Build();
        var services = new ServiceCollection();
        services.AddDetoxify(configuration.GetSection("Detoxify"));
        using var provider = services.BuildServiceProvider();
        var options = provider.GetRequiredService<Microsoft.Extensions.Options.IOptions<DetoxifyOptions>>().Value;
        Assert.Equal(TimeSpan.FromMilliseconds(100), options.CacheTimeout);
        Assert.Null(options.CacheStore);
    }

    // ---- The Redis adapter ----

    [Fact]
    public async Task TheRedisStoreCallsTheTwoFunctionsItIsGiven()
    {
        var kept = new Dictionary<string, (string Value, TimeSpan Expiry)>();
        Task<string?> Get(string key) => Task.FromResult(kept.TryGetValue(key, out var entry) ? entry.Value : null);
        Task Set(string key, string value, TimeSpan expiry)
        {
            kept[key] = (value, expiry);
            return Task.CompletedTask;
        }

        IDetoxifyCacheStore store = new DetoxifyRedisStore(Get, Set);
        Assert.Null(await store.GetAsync("k", default));
        await store.SetAsync("k", "v", TimeSpan.FromHours(6), default);
        Assert.Equal("v", await store.GetAsync("k", default));
        Assert.Equal(TimeSpan.FromHours(6), kept["k"].Expiry);

        // Its own lifetime replaces the client's, in whole seconds.
        store = new DetoxifyRedisStore(Get, Set, TimeSpan.FromSeconds(89.5));
        await store.SetAsync("k", "v", TimeSpan.FromHours(6), default);
        Assert.Equal(TimeSpan.FromSeconds(90), kept["k"].Expiry);

        Assert.Throws<ArgumentOutOfRangeException>(() => new DetoxifyRedisStore(Get, Set, TimeSpan.Zero));
        Assert.Throws<ArgumentNullException>(() => new DetoxifyRedisStore(null!, Set));
        Assert.Throws<ArgumentNullException>(() => new DetoxifyRedisStore(Get, null!));
    }

    // ---- The SQL adapter ----

    private static readonly (DetoxifySqlDialect Dialect, string Name)[] Dialects =
    {
        (DetoxifySqlDialect.Postgres, "postgres"), (DetoxifySqlDialect.MySql, "mysql"), (DetoxifySqlDialect.Sqlite, "sqlite"),
    };

    /// <summary>The statement as cache.json writes it: ? for each value, which must be numbered in order.</summary>
    private static string Unnumbered(string sql)
    {
        var next = 0;
        return Regex.Replace(sql, @"@p(\d+)", match =>
        {
            Assert.Equal((++next).ToString(), match.Groups[1].Value);
            return "?";
        });
    }

    [Fact]
    public void SendsTheStatementsEveryClientSends()
    {
        var sql = Spec.GetProperty("sql");
        Assert.Equal(DetoxifySqlStore.DefaultTable, sql.GetProperty("table").GetString());
        Assert.Equal(Dialects.Select(dialect => dialect.Name), sql.GetProperty("dialects").EnumerateArray().Select(name => name.GetString()));

        foreach (var (dialect, name) in Dialects)
        {
            foreach (var table in new[] { null, "My_cache2" })
            {
                var statements = table is null ? DetoxifySqlStore.StatementsFor(dialect) : DetoxifySqlStore.StatementsFor(dialect, table);
                string Expected(JsonElement text) => text.GetString()!.Replace("{table}", table ?? "detoxify_cache");
                Assert.Equal(Expected(sql.GetProperty("createTable")), statements.CreateTable);
                Assert.Equal(Expected(sql.GetProperty("get")), Unnumbered(statements.Get));
                Assert.Equal(Expected(sql.GetProperty("set").GetProperty(name)), Unnumbered(statements.Set));
                Assert.Equal(Expected(sql.GetProperty("purge")), Unnumbered(statements.Purge));
            }
        }
    }

    [Fact]
    public void RefusesATableThatIsNotAPlainName()
    {
        foreach (var table in new[] { "", "1cache", "my cache", "cache;drop", "a-b", "a.b", "\"cache\"", "cache\n", "café", null })
        {
            Assert.Throws<ArgumentException>(() => DetoxifySqlStore.StatementsFor(DetoxifySqlDialect.Postgres, table!));
            Assert.Throws<ArgumentException>(() => new DetoxifySqlStore(() => new SqliteConnection(), DetoxifySqlDialect.Sqlite, table!));
        }
        Assert.Throws<ArgumentException>(() => DetoxifySqlStore.StatementsFor((DetoxifySqlDialect)7));
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            new DetoxifySqlStore(() => new SqliteConnection(), DetoxifySqlDialect.Sqlite, timeToLive: TimeSpan.FromMilliseconds(10)));
        Assert.Throws<ArgumentNullException>(() => new DetoxifySqlStore((Func<DbConnection>)null!, DetoxifySqlDialect.Sqlite));
    }

    /// <summary>A connection that only records what it is asked to run. Its parameters are SQLite's, to save writing a collection.</summary>
    private sealed class RecordingConnection : DbConnection
    {
        private readonly List<(string Sql, object?[] Values)> _sent;
        private ConnectionState _state = ConnectionState.Closed;

        public RecordingConnection(List<(string Sql, object?[] Values)> sent) => _sent = sent;

        public bool Returned { get; private set; }

        [System.Diagnostics.CodeAnalysis.AllowNull]
        public override string ConnectionString { get; set; } = "";

        public override string Database => "";

        public override string DataSource => "";

        public override string ServerVersion => "";

        public override ConnectionState State => _state;

        public override void ChangeDatabase(string databaseName) => throw new NotSupportedException();

        public override void Open() => _state = ConnectionState.Open;

        public override void Close() => _state = ConnectionState.Closed;

        protected override DbTransaction BeginDbTransaction(IsolationLevel isolationLevel) => throw new NotSupportedException();

        protected override DbCommand CreateDbCommand() => new Command(this);

        protected override void Dispose(bool disposing)
        {
            Returned = true;
            base.Dispose(disposing);
        }

        private sealed class Command : DbCommand
        {
            private readonly RecordingConnection _connection;
            private readonly SqliteCommand _parameters = new();

            public Command(RecordingConnection connection) => _connection = connection;

            [System.Diagnostics.CodeAnalysis.AllowNull]
            public override string CommandText { get; set; } = "";

            public override int CommandTimeout { get; set; }

            public override CommandType CommandType { get; set; }

            public override bool DesignTimeVisible { get; set; }

            public override UpdateRowSource UpdatedRowSource { get; set; }

            protected override DbConnection? DbConnection { get; set; }

            protected override DbParameterCollection DbParameterCollection => _parameters.Parameters;

            protected override DbTransaction? DbTransaction { get; set; }

            public override void Cancel()
            {
            }

            public override void Prepare()
            {
            }

            protected override DbParameter CreateDbParameter() => _parameters.CreateParameter();

            protected override DbDataReader ExecuteDbDataReader(CommandBehavior behavior) => throw new NotSupportedException();

            public override int ExecuteNonQuery()
            {
                Record();
                return 1;
            }

            public override object? ExecuteScalar()
            {
                Record();
                return "kept";
            }

            private void Record()
            {
                Assert.Equal(ConnectionState.Open, _connection.State);
                var parameters = _parameters.Parameters.Cast<DbParameter>().ToList();
                Assert.Equal(Enumerable.Range(1, parameters.Count).Select(index => "@p" + index), parameters.Select(parameter => parameter.ParameterName));
                _connection._sent.Add((CommandText, parameters.Select(parameter => parameter.Value).ToArray()));
            }
        }
    }

    [Fact]
    public async Task TheSqlStoreSendsItsStatementsWithTheValuesInOrder()
    {
        foreach (var (dialect, _) in Dialects)
        {
            var sent = new List<(string Sql, object?[] Values)>();
            var connections = new List<RecordingConnection>();
            DbConnection Connect()
            {
                connections.Add(new RecordingConnection(sent));
                return connections[^1];
            }

            var store = new DetoxifySqlStore(Connect, dialect) { Now = () => 1000 };
            var statements = DetoxifySqlStore.StatementsFor(dialect);
            Assert.Equal("kept", await store.GetAsync("k", default));
            await store.SetAsync("k", "v", TimeSpan.FromSeconds(60), default);
            await store.PurgeExpiredAsync();
            await store.CreateTableAsync();
            // Its own lifetime replaces the client's.
            await new DetoxifySqlStore(Connect, dialect, "other", TimeSpan.FromSeconds(5)) { Now = () => 1000 }
                .SetAsync("k", "v", TimeSpan.FromSeconds(60), default);

            Assert.Equal(
                new[] { statements.Get, statements.Set, statements.Purge, statements.CreateTable, DetoxifySqlStore.StatementsFor(dialect, "other").Set },
                sent.Select(entry => entry.Sql));
            Assert.Equal(new object?[] { "k", 1000L }, sent[0].Values);
            Assert.Equal(new object?[] { "k", "v", 1060L }, sent[1].Values);
            Assert.Equal(new object?[] { 1000L }, sent[2].Values);
            Assert.Empty(sent[3].Values);
            Assert.Equal(new object?[] { "k", "v", 1005L }, sent[4].Values);
            // Each connection is handed back.
            Assert.Equal(5, connections.Count);
            Assert.All(connections, connection => Assert.True(connection.Returned));
        }
    }

    /// <summary>What every real database must do, through the store alone and then through a client.</summary>
    private static async Task ExerciseAsync(Func<DbConnection> connect, Func<string, TimeSpan?, DetoxifySqlStore> make)
    {
        var table = "detoxify_test_" + Guid.NewGuid().ToString("N");
        var now = 1_000_000L;
        var store = make(table, null);
        store.Now = () => now;
        await store.CreateTableAsync();
        try
        {
            await store.CreateTableAsync(); // again does nothing
            Assert.Null(await store.GetAsync("k", default));
            await store.SetAsync("k", "one", TimeSpan.FromSeconds(60), default);
            await store.SetAsync("k", "two", TimeSpan.FromSeconds(60), default);
            await store.SetAsync("other", "kept", TimeSpan.FromSeconds(600), default);
            Assert.Equal("two", await store.GetAsync("k", default));

            // Past its time a row is not read, and purging deletes it and no other.
            now += 59;
            Assert.Equal("two", await store.GetAsync("k", default));
            now += 1;
            Assert.Null(await store.GetAsync("k", default));
            await store.PurgeExpiredAsync();
            now -= 60;
            Assert.Null(await store.GetAsync("k", default));
            Assert.Equal("kept", await store.GetAsync("other", default));

            // An adapter's own lifetime.
            var brief = make(table, TimeSpan.FromSeconds(5));
            brief.Now = () => now;
            await brief.SetAsync("brief", "v", TimeSpan.FromSeconds(600), default);
            now += 5;
            Assert.Null(await store.GetAsync("brief", default));

            // And two clients sharing it, on the real clock.
            store.Now = () => DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            var text = "a text " + Guid.NewGuid();
            var failures = new List<Exception>();
            void Configure(DetoxifyOptions options)
            {
                options.CacheTimeout = TimeSpan.FromSeconds(10);
                options.OnCacheError = (error, _) => failures.Add(error);
            }

            var first = new Api();
            var second = new Api();
            var result = await Client(first, store, Configure).AnalyzeAsync(text);
            AssertSame(result, await Client(second, store, Configure).AnalyzeAsync(text));
            Assert.Empty(failures);
            Assert.Equal((1, 0), (first.Calls, second.Calls));
            Assert.Equal(Ok, await store.GetAsync(CacheCodec.Key(BaseUrl, text), default));
        }
        finally
        {
            using var connection = connect();
            await connection.OpenAsync();
            using var drop = connection.CreateCommand();
            drop.CommandText = $"DROP TABLE {table}";
            await drop.ExecuteNonQueryAsync();
        }
    }

    [Fact]
    public async Task KeepsResultsInSqlite()
    {
        var file = Path.Combine(Path.GetTempPath(), "detoxify-test-" + Guid.NewGuid().ToString("N") + ".db");
        var connectionString = new SqliteConnectionStringBuilder { DataSource = file, Pooling = false }.ToString();
        try
        {
            DbConnection Connect() => new SqliteConnection(connectionString);
            await ExerciseAsync(Connect, (table, timeToLive) => new DetoxifySqlStore(Connect, DetoxifySqlDialect.Sqlite, table, timeToLive));
        }
        finally
        {
            File.Delete(file);
        }
    }

    // ---- Real stores, each only when its variable names one ----

    private static Uri? Named(string variable) =>
        Environment.GetEnvironmentVariable(variable) is { Length: > 0 } url ? new Uri(url) : null;

    private static (string User, string Password) UserOf(Uri url)
    {
        var parts = url.UserInfo.Split(':', 2);
        return (Uri.UnescapeDataString(parts[0]), parts.Length > 1 ? Uri.UnescapeDataString(parts[1]) : "");
    }

    [Fact]
    public async Task KeepsResultsInPostgres()
    {
        if (Named("DETOXIFY_TEST_POSTGRES_URL") is not { } url) return;
        var (user, password) = UserOf(url);
        var connectionString = new Npgsql.NpgsqlConnectionStringBuilder
        {
            Host = url.Host,
            Port = url.IsDefaultPort ? 5432 : url.Port,
            Username = user,
            Password = password,
            Database = url.AbsolutePath.TrimStart('/'),
        }.ToString();

        DbConnection Connect() => new Npgsql.NpgsqlConnection(connectionString);
#if NET10_0_OR_GREATER
        await using var dataSource = Npgsql.NpgsqlDataSource.Create(connectionString);
        // Older runtimes get the build that has no DbDataSource.
        await ExerciseAsync(Connect, (table, timeToLive) => new DetoxifySqlStore(dataSource, DetoxifySqlDialect.Postgres, table, timeToLive));
#endif
        await ExerciseAsync(Connect, (table, timeToLive) => new DetoxifySqlStore(Connect, DetoxifySqlDialect.Postgres, table, timeToLive));
    }

    [Fact]
    public async Task KeepsResultsInMySqlOrMariaDb()
    {
        if (Named("DETOXIFY_TEST_MYSQL_URL") is not { } url) return;
        var (user, password) = UserOf(url);
        var connectionString = new MySqlConnector.MySqlConnectionStringBuilder
        {
            Server = url.Host,
            Port = (uint)(url.IsDefaultPort ? 3306 : url.Port),
            UserID = user,
            Password = password,
            Database = url.AbsolutePath.TrimStart('/'),
        }.ToString();

        DbConnection Connect() => new MySqlConnector.MySqlConnection(connectionString);
        await ExerciseAsync(Connect, (table, timeToLive) => new DetoxifySqlStore(Connect, DetoxifySqlDialect.MySql, table, timeToLive));
    }

    [Fact]
    public async Task KeepsResultsInRedis()
    {
        if (Named("DETOXIFY_TEST_REDIS_URL") is not { } url) return;
        var configuration = new StackExchange.Redis.ConfigurationOptions { EndPoints = { { url.Host, url.IsDefaultPort ? 6379 : url.Port } } };
        var (user, password) = UserOf(url);
        if (user.Length > 0) configuration.User = user;
        if (password.Length > 0) configuration.Password = password;
        await using var redis = await StackExchange.Redis.ConnectionMultiplexer.ConnectAsync(configuration);

        // As the README shows it.
        var db = redis.GetDatabase();
        var store = new DetoxifyRedisStore(
            async key => await db.StringGetAsync(key),
            (key, value, timeToLive) => db.StringSetAsync(key, value, timeToLive));

        var text = "a text " + Guid.NewGuid();
        var key = CacheCodec.Key(BaseUrl, text);
        try
        {
            Assert.Null(await store.GetAsync(key, default));
            var failures = new List<Exception>();
            void Configure(DetoxifyOptions options)
            {
                options.CacheTimeout = TimeSpan.FromSeconds(10);
                options.OnCacheError = (error, _) => failures.Add(error);
            }

            var first = new Api();
            var second = new Api();
            var result = await Client(first, store, Configure).AnalyzeAsync(text);
            AssertSame(result, await Client(second, store, Configure).AnalyzeAsync(text));
            Assert.Empty(failures);
            Assert.Equal((1, 0), (first.Calls, second.Calls));
            Assert.Equal(Ok, (string?)await db.StringGetAsync(key));
            var left = await db.KeyTimeToLiveAsync(key);
            Assert.InRange(left!.Value.TotalSeconds, 21500, 21600);

            // Its own lifetime, and a value that is replaced.
            var brief = new DetoxifyRedisStore(
                async k => await db.StringGetAsync(k),
                (k, value, timeToLive) => db.StringSetAsync(k, value, timeToLive),
                TimeSpan.FromSeconds(30));
            await ((IDetoxifyCacheStore)brief).SetAsync(key, "replaced", TimeSpan.FromHours(6), default);
            Assert.Equal("replaced", await store.GetAsync(key, default));
            Assert.InRange((await db.KeyTimeToLiveAsync(key))!.Value.TotalSeconds, 1, 30);
        }
        finally
        {
            await db.KeyDeleteAsync(key);
        }
    }
}
