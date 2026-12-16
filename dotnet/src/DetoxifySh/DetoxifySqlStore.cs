using System;
using System.Data;
using System.Data.Common;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace DetoxifySh
{
    /// <summary>The database a <see cref="DetoxifySqlStore"/> talks to.</summary>
    public enum DetoxifySqlDialect
    {
        /// <summary>PostgreSQL.</summary>
        Postgres = 0,

        /// <summary>MySQL, and MariaDB too.</summary>
        MySql = 1,

        /// <summary>SQLite.</summary>
        Sqlite = 2,
    }

    /// <summary>
    /// The statements a <see cref="DetoxifySqlStore"/> sends, for a migration or a look at what it
    /// does. Values are the parameters <c>@p1</c>, <c>@p2</c> and <c>@p3</c>, in order.
    /// </summary>
    public sealed class DetoxifySqlStatements
    {
        internal DetoxifySqlStatements(string createTable, string get, string set, string purge)
        {
            CreateTable = createTable;
            Get = get;
            Set = set;
            Purge = purge;
        }

        /// <summary>Creates the table if it is not there. No parameters.</summary>
        public string CreateTable { get; }

        /// <summary>Reads a value: the key, then the time now.</summary>
        public string Get { get; }

        /// <summary>Writes a value: the key, the value, then the time it expires.</summary>
        public string Set { get; }

        /// <summary>Deletes the rows past their time: the time now.</summary>
        public string Purge { get; }
    }

    /// <summary>
    /// Keeps results in a table of your PostgreSQL, MariaDB, MySQL or SQLite database, through
    /// ADO.NET and the driver you already use (Npgsql, MySqlConnector, Microsoft.Data.Sqlite). This
    /// package depends on no driver.
    /// </summary>
    /// <example>
    /// <code>
    /// var store = new DetoxifySqlStore(dataSource, DetoxifySqlDialect.Postgres);
    /// await store.CreateTableAsync(); // once; or put store.Statements.CreateTable in a migration
    /// </code>
    /// </example>
    /// <remarks>
    /// It uses one table and never creates it unasked. Times are seconds since 1970 by this
    /// machine's clock, so no statement depends on the database's.
    /// </remarks>
    public sealed class DetoxifySqlStore : IDetoxifyCacheStore
    {
        /// <summary>The table's name unless another is given.</summary>
        public const string DefaultTable = "detoxify_cache";

        // \z, not $: $ also matches before a line feed at the end.
        private static readonly Regex PlainName = new Regex(@"\A[A-Za-z_][A-Za-z0-9_]*\z", RegexOptions.CultureInvariant);

        private readonly Func<DbConnection> _connect;
        private readonly long? _seconds;

        /// <param name="connect">
        /// Gives a new connection each time it is called, such as <c>() => new NpgsqlConnection(connectionString)</c>.
        /// The store opens it and disposes it, which with a pooling driver returns it to the pool.
        /// </param>
        /// <param name="dialect">Which database it is.</param>
        /// <param name="table">The table's name: letters, digits and underscores, not starting with a digit.</param>
        /// <param name="timeToLive">How long a result is kept, in place of the client's six hours. Whole seconds, rounded up.</param>
        /// <exception cref="ArgumentException">If <paramref name="table"/> is not a plain name, or the dialect is not one of the three.</exception>
        /// <exception cref="ArgumentOutOfRangeException">If <paramref name="timeToLive"/> is under a second.</exception>
        public DetoxifySqlStore(Func<DbConnection> connect, DetoxifySqlDialect dialect, string table = DefaultTable, TimeSpan? timeToLive = null)
        {
            _connect = connect ?? throw new ArgumentNullException(nameof(connect));
            Statements = StatementsFor(dialect, table);
            _seconds = CacheCodec.Seconds(timeToLive);
        }

#if NET
        /// <summary>The same, on a data source (<c>NpgsqlDataSource</c>, <c>MySqlDataSource</c>), which is not disposed.</summary>
        /// <param name="dataSource">Where connections come from.</param>
        /// <param name="dialect">Which database it is.</param>
        /// <param name="table">The table's name: letters, digits and underscores, not starting with a digit.</param>
        /// <param name="timeToLive">How long a result is kept, in place of the client's six hours. Whole seconds, rounded up.</param>
        /// <exception cref="ArgumentException">If <paramref name="table"/> is not a plain name, or the dialect is not one of the three.</exception>
        /// <exception cref="ArgumentOutOfRangeException">If <paramref name="timeToLive"/> is under a second.</exception>
        public DetoxifySqlStore(DbDataSource dataSource, DetoxifySqlDialect dialect, string table = DefaultTable, TimeSpan? timeToLive = null)
            : this((dataSource ?? throw new ArgumentNullException(nameof(dataSource))).CreateConnection, dialect, table, timeToLive)
        {
        }
#endif

        /// <summary>The statements this store sends.</summary>
        public DetoxifySqlStatements Statements { get; }

        /// <summary>Seconds since 1970. Replaced in tests.</summary>
        internal Func<long> Now { get; set; } = () => DateTimeOffset.UtcNow.ToUnixTimeSeconds();

        /// <summary>The statements a store with this dialect and table sends.</summary>
        /// <exception cref="ArgumentException">If <paramref name="table"/> is not a plain name, or the dialect is not one of the three.</exception>
        public static DetoxifySqlStatements StatementsFor(DetoxifySqlDialect dialect, string table = DefaultTable)
        {
            var upsert = dialect switch
            {
                DetoxifySqlDialect.Postgres => "ON CONFLICT (cache_key) DO UPDATE SET cache_value = EXCLUDED.cache_value, expires_at = EXCLUDED.expires_at",
                DetoxifySqlDialect.MySql => "ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)",
                DetoxifySqlDialect.Sqlite => "ON CONFLICT (cache_key) DO UPDATE SET cache_value = excluded.cache_value, expires_at = excluded.expires_at",
                _ => throw new ArgumentException("The dialect must be Postgres, MySql or Sqlite.", nameof(dialect)),
            };
            // The name goes into the statement as written, so it may be nothing but a plain name.
            if (table is null || !PlainName.IsMatch(table))
            {
                throw new ArgumentException("The table must be letters, digits and underscores, not starting with a digit.", nameof(table));
            }
            return new DetoxifySqlStatements(
                $"CREATE TABLE IF NOT EXISTS {table} (cache_key VARCHAR(80) PRIMARY KEY, cache_value TEXT NOT NULL, expires_at BIGINT NOT NULL)",
                $"SELECT cache_value FROM {table} WHERE cache_key = @p1 AND expires_at > @p2",
                $"INSERT INTO {table} (cache_key, cache_value, expires_at) VALUES (@p1, @p2, @p3) {upsert}",
                $"DELETE FROM {table} WHERE expires_at <= @p1");
        }

        /// <inheritdoc />
        public async ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken) =>
            await RunAsync(Statements.Get, true, cancellationToken, key, Now()).ConfigureAwait(false) as string;

        /// <inheritdoc />
        public async ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken) =>
            await RunAsync(Statements.Set, false, cancellationToken, key, value, Now() + (_seconds ?? (long)Math.Ceiling(timeToLive.TotalSeconds))).ConfigureAwait(false);

        /// <summary>Creates the table if it is not there. Never called for you.</summary>
        public Task CreateTableAsync(CancellationToken cancellationToken = default) =>
            RunAsync(Statements.CreateTable, false, cancellationToken);

        /// <summary>
        /// Deletes the rows past their time, for a scheduled job. They are never read; this only
        /// saves space.
        /// </summary>
        public Task PurgeExpiredAsync(CancellationToken cancellationToken = default) =>
            RunAsync(Statements.Purge, false, cancellationToken, Now());

        private async Task<object?> RunAsync(string sql, bool read, CancellationToken cancellationToken, params object[] values)
        {
            using var connection = _connect();
            if (connection.State != ConnectionState.Open) await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
            using var command = connection.CreateCommand();
            command.CommandText = sql;
            for (var i = 0; i < values.Length; i++)
            {
                var parameter = command.CreateParameter();
                parameter.ParameterName = "@p" + (i + 1);
                parameter.Value = values[i];
                command.Parameters.Add(parameter);
            }
            if (read) return await command.ExecuteScalarAsync(cancellationToken).ConfigureAwait(false);
            await command.ExecuteNonQueryAsync(cancellationToken).ConfigureAwait(false);
            return null;
        }
    }
}
