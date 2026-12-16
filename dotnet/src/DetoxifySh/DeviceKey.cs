using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace DetoxifySh
{
    /// <summary>
    /// A device key: what locks a publishable key to one device.
    /// </summary>
    /// <remarks>
    /// The device makes a P-256 key pair. Its <see cref="Thumbprint"/> goes to your server, which
    /// asks for a publishable key locked to it (<see cref="PublishableKeyOptions.DeviceKey"/>). Each
    /// request then carries a short proof signed by the private half (the <c>DPoP</c> header of
    /// RFC 9449), so a copy of the publishable key is useless anywhere else.
    ///
    /// <see cref="Create"/> keeps the private key in memory, so it lasts as long as the process.
    /// To keep one device key across launches, give the constructor an <see cref="ECDsa"/> backed
    /// by the platform's key store, where the private key cannot be read out.
    /// </remarks>
    public sealed class DeviceKey : IDisposable
    {
        // secp256r1, the curve ES256 signs with.
        private const string P256 = "1.2.840.10045.3.1.7";

        private readonly ECDsa _key;
        private readonly bool _ownsKey;
        private readonly string _x;
        private readonly string _y;

        /// <summary>
        /// The device key for a P-256 key of your own, such as one the platform's key store holds.
        /// The key is not disposed with this object.
        /// </summary>
        /// <exception cref="ArgumentException">If the key is not on the P-256 curve.</exception>
        public DeviceKey(ECDsa key)
            : this(key ?? throw new ArgumentNullException(nameof(key)), ownsKey: false)
        {
        }

        private DeviceKey(ECDsa key, bool ownsKey)
        {
            _key = key;
            _ownsKey = ownsKey;

            // Only the public half is asked for: a key store's private key cannot be exported.
            var parameters = key.ExportParameters(false);
            var x = parameters.Q.X;
            var y = parameters.Q.Y;
            if (!IsP256(parameters.Curve) || x is null || y is null || x.Length != 32 || y.Length != 32)
            {
                throw new ArgumentException("A device key must be an ECDSA P-256 key.", nameof(key));
            }
            _x = Base64Url(x);
            _y = Base64Url(y);

            // RFC 7638: the required members in this order, with no whitespace.
            Thumbprint = Sha256($"{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{_x}\",\"y\":\"{_y}\"}}");
        }

        /// <summary>
        /// What your server passes as <see cref="PublishableKeyOptions.DeviceKey"/> when it creates
        /// the publishable key: the RFC 7638 SHA-256 thumbprint of the public key. Not a secret.
        /// </summary>
        public string Thumbprint { get; }

        /// <summary>Makes a new device key, held in memory. Dispose it when the app is done with it.</summary>
        public static DeviceKey Create() => new DeviceKey(ECDsa.Create(ECCurve.NamedCurves.nistP256), ownsKey: true);

        /// <inheritdoc />
        public override string ToString() => $"DeviceKey {{ Thumbprint = {Thumbprint} }}";

        /// <summary>
        /// A proof that this device is making this request with this publishable key: the
        /// <c>DPoP</c> header's value. A new one for every request, because the API accepts each
        /// only once and for about a minute.
        /// </summary>
        internal string Proof(string method, Uri url, string publishableKey)
        {
            var id = new byte[16];
            using (var random = RandomNumberGenerator.Create()) random.GetBytes(id);

            var header = Json(writer =>
            {
                writer.WriteString("typ", "dpop+jwt");
                writer.WriteString("alg", "ES256");
                writer.WriteStartObject("jwk");
                writer.WriteString("kty", "EC");
                writer.WriteString("crv", "P-256");
                writer.WriteString("x", _x);
                writer.WriteString("y", _y);
                writer.WriteEndObject();
            });
            var payload = Json(writer =>
            {
                writer.WriteString("jti", Base64Url(id));
                writer.WriteString("htm", method);
                // The address without its query or fragment.
                writer.WriteString("htu", url.GetLeftPart(UriPartial.Path));
                writer.WriteNumber("iat", DateTimeOffset.UtcNow.ToUnixTimeSeconds());
                writer.WriteString("ath", Sha256(publishableKey));
            });
            var signed = $"{Base64Url(header)}.{Base64Url(payload)}";

            byte[] signature;
            // Clients on several threads share one device key, and an ECDsa is not safe to share.
            lock (_key) signature = _key.SignData(Encoding.ASCII.GetBytes(signed), HashAlgorithmName.SHA256);

            // .NET signs ECDSA as r then s, which is the form a JWS wants. A key store's own
            // implementation that answers in DER would be refused by the API with no reason a
            // person could act on, so it is caught here.
            if (signature.Length != 64)
            {
                throw DetoxifyException.Configuration("The device key signed in a form other than r then s (IEEE P1363), which a device proof needs.");
            }
            return $"{signed}.{Base64Url(signature)}";
        }

        /// <summary>Disposes the key <see cref="Create"/> made; a key of your own is left alone.</summary>
        public void Dispose()
        {
            if (_ownsKey) _key.Dispose();
        }

        // Platforms name the curve differently: by its identifier, or by one of its names only.
        private static bool IsP256(ECCurve curve) =>
            curve.IsNamed
            && (curve.Oid.Value == P256
                || (string.IsNullOrEmpty(curve.Oid.Value)
                    && (curve.Oid.FriendlyName == "nistP256" || curve.Oid.FriendlyName == "ECDSA_P256" || curve.Oid.FriendlyName == "secp256r1")));

        private static byte[] Json(Action<Utf8JsonWriter> write)
        {
            using var stream = new MemoryStream();
            using (var writer = new Utf8JsonWriter(stream))
            {
                writer.WriteStartObject();
                write(writer);
                writer.WriteEndObject();
            }
            return stream.ToArray();
        }

        private static string Sha256(string text)
        {
            using var sha = SHA256.Create();
            return Base64Url(sha.ComputeHash(Encoding.UTF8.GetBytes(text)));
        }

        // Base64url without padding.
        private static string Base64Url(byte[] bytes) =>
            Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    }
}
