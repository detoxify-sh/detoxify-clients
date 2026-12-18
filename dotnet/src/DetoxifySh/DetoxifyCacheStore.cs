using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace DetoxifySh
{
    /// <summary>
    /// Somewhere to keep results other than this process's memory: Redis, a database table, anything
    /// that can keep a string under a key for a while. Give one as <see cref="DetoxifyOptions.CacheStore"/>
    /// (or register one as a service before <c>AddDetoxify</c>) and every process that shares it
    /// shares the results. <see cref="DetoxifyRedisStore"/> and <see cref="DetoxifySqlStore"/> make
    /// one from a connection you already have.
    /// </summary>
    /// <remarks>
    /// A store never fails a call: a read that throws or is slow is a miss, and a write that throws
    /// or is slow is dropped (see <see cref="DetoxifyOptions.CacheTimeout"/> and
    /// <see cref="DetoxifyOptions.OnCacheError"/>). The key is a hash, never the text. Both methods
    /// may be called from many threads at once.
    /// </remarks>
    public interface IDetoxifyCacheStore
    {
        /// <summary>The string kept under <paramref name="key"/>, or null when there is none.</summary>
        ValueTask<string?> GetAsync(string key, CancellationToken cancellationToken);

        /// <summary>Keeps <paramref name="value"/> under <paramref name="key"/> for <paramref name="timeToLive"/>.</summary>
        ValueTask SetAsync(string key, string value, TimeSpan timeToLive, CancellationToken cancellationToken);
    }

    /// <summary>Which operation of a cache store failed.</summary>
    public enum DetoxifyCacheOperation
    {
        /// <summary>A read.</summary>
        Get = 0,

        /// <summary>A write.</summary>
        Set = 1,
    }

    /// <summary>
    /// What a store is given: the same keys and values in every Detoxify client, so clients in
    /// different languages share one store.
    /// </summary>
    internal static class CacheCodec
    {
        public const string KeyPrefix = "detoxify:v1:";

        /// <summary>The prefix of a key for a request that names a model.</summary>
        public const string ModelKeyPrefix = "detoxify:v3:";

        /// <summary>A hash of the address and the text, so a store holds nothing a person wrote.</summary>
        public static string Key(string baseUrl, string text, string? model = null)
        {
            // With no model named the key is what it was before there were models to name, so
            // results kept then are still found. A named model has a prefix and a hash of its own.
            var prefix = model is null ? KeyPrefix : ModelKeyPrefix;
            var hashed = baseUrl.TrimEnd('/') + "\n" + (model is null ? text : model + "\n" + text);
            using var sha = SHA256.Create();
            var digest = sha.ComputeHash(Encoding.UTF8.GetBytes(hashed));
            var key = new StringBuilder(prefix, prefix.Length + digest.Length * 2);
            foreach (var value in digest) key.Append(value.ToString("x2"));
            return key.ToString();
        }

        /// <summary>A result as a store keeps it: the API's own JSON, and nothing else.</summary>
        public static string Encode(AnalyzeResult result)
        {
            using var stream = new MemoryStream();
            using (var writer = new Utf8JsonWriter(stream))
            {
                var scores = result.Scores;
                writer.WriteStartObject();
                writer.WriteString("model", result.Model);
                writer.WriteStartObject("scores");
                // The scores the result has, in the API's order.
                void Write(string name, double? score)
                {
                    if (score is double value) writer.WriteNumber(name, value);
                }
                Write("toxicity", scores.Toxicity);
                Write("severe_toxicity", scores.SevereToxicity);
                Write("obscene", scores.Obscene);
                Write("threat", scores.Threat);
                Write("insult", scores.Insult);
                Write("identity_attack", scores.IdentityAttack);
                Write("sexual_explicit", scores.SexualExplicit);
                writer.WriteEndObject();
                writer.WriteEndObject();
            }
            return Encoding.UTF8.GetString(stream.ToArray());
        }

        /// <summary>What a store answered, as a result; null for anything that is not one.</summary>
        public static AnalyzeResult? Decode(string value)
        {
            try
            {
                using var document = JsonDocument.Parse(value);
                return DetoxifyClient.ReadResult(document.RootElement);
            }
            catch (JsonException)
            {
                return null;
            }
        }

        /// <summary>The lifetime an adapter was given in place of the client's, in whole seconds.</summary>
        public static long? Seconds(TimeSpan? timeToLive)
        {
            if (timeToLive is not { } given) return null;
            if (given < TimeSpan.FromSeconds(1))
            {
                throw new ArgumentOutOfRangeException(nameof(timeToLive), given, "timeToLive must be a second or more.");
            }
            return (long)Math.Ceiling(given.TotalSeconds);
        }
    }
}
