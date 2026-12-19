using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Primitives;

namespace DetoxifySh
{
    /// <summary>
    /// What an asynchronous call needs that is not a request: the id a text's result has, and
    /// checking that a webhook delivery is genuine. Neither needs a client, a key or a mode.
    /// </summary>
    public static class DetoxifyWebhooks
    {
        /// <summary>How far a delivery's timestamp may be from now unless told otherwise.</summary>
        public static readonly TimeSpan DefaultTolerance = TimeSpan.FromSeconds(300);

        /// <summary>
        /// The id the result of scoring <paramref name="text"/> with <paramref name="model"/> has:
        /// what <see cref="IDetoxifyClient.SubmitAsync"/> answers with for them, computed here
        /// without a request. With it you can tell which text a webhook's delivery is about
        /// without keeping the ids you were given.
        /// </summary>
        /// <remarks>
        /// It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
        /// cleans it. No model named is the default model (<c>detoxify</c>).
        /// </remarks>
        public static string ResultId(string text, string? model = null)
        {
            if (text is null) throw new ArgumentNullException(nameof(text));
            using var sha = SHA256.Create();
            return Hex(sha.ComputeHash(Encoding.UTF8.GetBytes((model ?? DetoxifyClient.DefaultModel) + "\0" + Cleaned(text))));
        }

        /// <summary>
        /// Checks that a request to your webhook came from us, and returns what it says.
        /// </summary>
        /// <remarks>
        /// Throws a <see cref="DetoxifyException"/> of code <c>invalid_webhook</c> if the signature
        /// is not ours, the delivery is older than the tolerance (someone sending an old one again),
        /// or the body is not an event. Answer those with a 400, and anything this returns with a 2xx.
        /// </remarks>
        /// <param name="secret">The webhook's secret (<c>whsec_…</c>), as the console showed it.</param>
        /// <param name="headers">The request's headers. Names are matched whatever their case.</param>
        /// <param name="body">The request's body exactly as it arrived, before any JSON parsing: a body parsed and written out again is not the body that was signed.</param>
        /// <param name="tolerance">How far the delivery's timestamp may be from now. Default 300 seconds.</param>
        /// <param name="now">The present time. For tests; the default is the clock.</param>
        /// <exception cref="DetoxifyException">Code <c>invalid_webhook</c>: the delivery is not genuine. Code <c>invalid_configuration</c>: no secret was given.</exception>
        public static WebhookEvent Verify(string secret, IEnumerable<KeyValuePair<string, string>> headers, string body, TimeSpan? tolerance = null, DateTimeOffset? now = null)
        {
            if (headers is null) throw new ArgumentNullException(nameof(headers));
            if (body is null) throw new ArgumentNullException(nameof(body));
            return Verify(secret, name => First(headers, name, value => value), Encoding.UTF8.GetBytes(body), tolerance, now);
        }

        /// <summary>The same, with the body as the bytes that arrived.</summary>
        /// <inheritdoc cref="Verify(string, IEnumerable{KeyValuePair{string, string}}, string, TimeSpan?, DateTimeOffset?)" path="/*[not(self::summary)]"/>
        public static WebhookEvent Verify(string secret, IEnumerable<KeyValuePair<string, string>> headers, byte[] body, TimeSpan? tolerance = null, DateTimeOffset? now = null)
        {
            if (headers is null) throw new ArgumentNullException(nameof(headers));
            if (body is null) throw new ArgumentNullException(nameof(body));
            return Verify(secret, name => First(headers, name, value => value), body, tolerance, now);
        }

        /// <summary>The same, with headers as ASP.NET Core holds them (<c>Request.Headers</c>).</summary>
        /// <inheritdoc cref="Verify(string, IEnumerable{KeyValuePair{string, string}}, string, TimeSpan?, DateTimeOffset?)" path="/*[not(self::summary)]"/>
        public static WebhookEvent Verify(string secret, IEnumerable<KeyValuePair<string, StringValues>> headers, string body, TimeSpan? tolerance = null, DateTimeOffset? now = null)
        {
            if (headers is null) throw new ArgumentNullException(nameof(headers));
            if (body is null) throw new ArgumentNullException(nameof(body));
            return Verify(secret, name => First(headers, name, FirstOf), Encoding.UTF8.GetBytes(body), tolerance, now);
        }

        /// <summary>The same, with headers as ASP.NET Core holds them and the body as the bytes that arrived.</summary>
        /// <inheritdoc cref="Verify(string, IEnumerable{KeyValuePair{string, string}}, string, TimeSpan?, DateTimeOffset?)" path="/*[not(self::summary)]"/>
        public static WebhookEvent Verify(string secret, IEnumerable<KeyValuePair<string, StringValues>> headers, byte[] body, TimeSpan? tolerance = null, DateTimeOffset? now = null)
        {
            if (headers is null) throw new ArgumentNullException(nameof(headers));
            if (body is null) throw new ArgumentNullException(nameof(body));
            return Verify(secret, name => First(headers, name, FirstOf), body, tolerance, now);
        }

        /// <summary>The same, with headers as <c>System.Net.Http</c> holds them (<c>HttpRequestMessage.Headers</c>).</summary>
        /// <inheritdoc cref="Verify(string, IEnumerable{KeyValuePair{string, string}}, string, TimeSpan?, DateTimeOffset?)" path="/*[not(self::summary)]"/>
        public static WebhookEvent Verify(string secret, IEnumerable<KeyValuePair<string, IEnumerable<string>>> headers, string body, TimeSpan? tolerance = null, DateTimeOffset? now = null)
        {
            if (headers is null) throw new ArgumentNullException(nameof(headers));
            if (body is null) throw new ArgumentNullException(nameof(body));
            return Verify(secret, name => First(headers, name, values => values?.FirstOrDefault()), Encoding.UTF8.GetBytes(body), tolerance, now);
        }

        /// <summary>The same, with headers as <c>System.Net.Http</c> holds them and the body as the bytes that arrived.</summary>
        /// <inheritdoc cref="Verify(string, IEnumerable{KeyValuePair{string, string}}, string, TimeSpan?, DateTimeOffset?)" path="/*[not(self::summary)]"/>
        public static WebhookEvent Verify(string secret, IEnumerable<KeyValuePair<string, IEnumerable<string>>> headers, byte[] body, TimeSpan? tolerance = null, DateTimeOffset? now = null)
        {
            if (headers is null) throw new ArgumentNullException(nameof(headers));
            if (body is null) throw new ArgumentNullException(nameof(body));
            return Verify(secret, name => First(headers, name, values => values?.FirstOrDefault()), body, tolerance, now);
        }

        private static WebhookEvent Verify(string secret, Func<string, string?> header, byte[] body, TimeSpan? tolerance, DateTimeOffset? now)
        {
            if (string.IsNullOrEmpty(secret))
            {
                throw DetoxifyException.Configuration("Verifying a webhook needs the webhook's secret (whsec_…).");
            }

            var id = header("webhook-id");
            var timestamp = header("webhook-timestamp");
            var signature = header("webhook-signature");
            if (id is null || timestamp is null || signature is null)
            {
                throw Invalid("a webhook-id, webhook-timestamp or webhook-signature header is missing");
            }

            // Digits as ASCII has them: char.IsDigit takes other scripts' too.
            if (timestamp.Length == 0 || timestamp.Any(digit => digit < '0' || digit > '9'))
            {
                throw Invalid("its timestamp is not a whole number");
            }

            // In floating point, so no number of digits can overflow: one too long to be a time is just far from now.
            var sent = double.Parse(timestamp, NumberStyles.None, CultureInfo.InvariantCulture);
            var present = (now ?? DateTimeOffset.UtcNow).ToUnixTimeSeconds();
            if (Math.Abs(present - sent) > (tolerance ?? DefaultTolerance).TotalSeconds)
            {
                throw Invalid("its timestamp is too far from now");
            }

            var prefix = Encoding.UTF8.GetBytes(id + "." + timestamp + ".");
            var signed = new byte[prefix.Length + body.Length];
            Buffer.BlockCopy(prefix, 0, signed, 0, prefix.Length);
            Buffer.BlockCopy(body, 0, signed, prefix.Length, body.Length);

            byte[] expected;
            using (var hmac = new HMACSHA256(Encoding.UTF8.GetBytes(secret)))
            {
                expected = Encoding.ASCII.GetBytes("v1=" + Hex(hmac.ComputeHash(signed)));
            }

            var genuine = false;
            var versioned = false;
            // Every entry is compared, and each in full whatever differs, so the time taken says
            // nothing of which entry matched or where one differed.
            foreach (var entry in signature.Split(' '))
            {
                if (!entry.StartsWith("v1=", StringComparison.Ordinal)) continue;
                versioned = true;
                // As UTF-8, so that no character outside ASCII can be mistaken for one inside it.
                if (FixedTimeEquals(expected, Encoding.UTF8.GetBytes(entry))) genuine = true;
            }
            if (!versioned) throw Invalid("its signature header has no v1 signature");
            if (!genuine) throw Invalid("its signature does not match");

            return ReadEvent(body) ?? throw Invalid("its body is not an event");
        }

        private static DetoxifyException Invalid(string message) =>
            new DetoxifyException($"This is not a genuine webhook delivery: {message}.", "invalid_webhook", null);

        // The first header of that name, whatever its case; null when there is none.
        private static string? First<T>(IEnumerable<KeyValuePair<string, T>> headers, string name, Func<T, string?> first)
        {
            foreach (var header in headers)
            {
                if (!string.Equals(header.Key, name, StringComparison.OrdinalIgnoreCase)) continue;
                if (first(header.Value) is { } value) return value;
            }
            return null;
        }

        private static string? FirstOf(StringValues values) => values.Count == 0 ? null : values[0];

        private static bool FixedTimeEquals(byte[] expected, byte[] given)
        {
#if NET
            return CryptographicOperations.FixedTimeEquals(expected, given);
#else
            return SlowEquals(expected, given);
#endif
        }

#if !NET
        // The runtime's own fixed-time comparison is newer than this target. Never optimized, so
        // that the loop is not cut short once the answer is known.
        [MethodImpl(MethodImplOptions.NoInlining | MethodImplOptions.NoOptimization)]
        private static bool SlowEquals(byte[] expected, byte[] given)
        {
            var difference = expected.Length ^ given.Length;
            for (var i = 0; i < expected.Length; i++)
            {
                difference |= expected[i] ^ (i < given.Length ? given[i] : 0);
            }
            return difference == 0;
        }
#endif

        private static WebhookEvent? ReadEvent(byte[] body)
        {
            JsonElement root;
            try
            {
                using var document = JsonDocument.Parse(body);
                root = document.RootElement.Clone();
            }
            catch (JsonException)
            {
                return null;
            }

            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("id", out var id) || id.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("type", out var type) || type.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("created", out var created) || created.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("environment", out var environment) || environment.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("result_id", out var resultId) || resultId.ValueKind != JsonValueKind.String)
            {
                return null;
            }

            return new WebhookEvent(
                id.GetString()!,
                type.GetString()!,
                created.GetString()!,
                environment.GetString()!,
                resultId.GetString()!,
                root.TryGetProperty("result", out var result) ? DetoxifyClient.ReadResult(result) : null,
                root.TryGetProperty("error", out var error) ? DetoxifyClient.ReadResultError(error) : null);
        }

        private static string Hex(byte[] bytes)
        {
            const string Digits = "0123456789abcdef";
            var hex = new StringBuilder(bytes.Length * 2);
            foreach (var octet in bytes) hex.Append(Digits[octet >> 4]).Append(Digits[octet & 15]);
            return hex.ToString();
        }

        // The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
        // here and not left to char.IsWhiteSpace or Trim, so that it is the same list every client carries.
        private static bool IsWhitespace(char character)
        {
            switch ((int)character)
            {
                case 0x09:
                case 0x0A:
                case 0x0B:
                case 0x0C:
                case 0x0D:
                case 0x20:
                case 0xA0:
                case 0x1680:
                case 0x2000:
                case 0x2001:
                case 0x2002:
                case 0x2003:
                case 0x2004:
                case 0x2005:
                case 0x2006:
                case 0x2007:
                case 0x2008:
                case 0x2009:
                case 0x200A:
                case 0x2028:
                case 0x2029:
                case 0x202F:
                case 0x205F:
                case 0x3000:
                case 0xFEFF:
                    return true;
                default:
                    return false;
            }
        }

        // A text as the API cleans it before it measures, scores or names it: no whitespace at
        // either end, and each run of whitespace inside as one space.
        private static string Cleaned(string text)
        {
            var cleaned = new StringBuilder(text.Length);
            var pending = false;
            // Every whitespace code point is in the basic plane, so code units will do.
            foreach (var character in text)
            {
                if (IsWhitespace(character))
                {
                    pending = cleaned.Length > 0;
                }
                else
                {
                    if (pending) cleaned.Append(' ');
                    cleaned.Append(character);
                    pending = false;
                }
            }
            return cleaned.ToString();
        }
    }
}
