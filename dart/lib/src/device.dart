// Device keys: what locks a publishable key to one device.
//
// The app holds a P-256 key pair, its private half in the platform's key store. The public
// key's thumbprint goes to your server, which asks for a publishable key locked to it
// (`deviceKey`). Each request then carries a short proof signed by the private half (the
// `DPoP` header of RFC 9449), so a copy of the publishable key is useless anywhere else.
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'errors.dart';
import 'sha256.dart';

/// Signs [data] with the device's private key: ECDSA over P-256 with SHA-256 (ES256). It is
/// given the message itself, not its hash, and returns the signature as r then s, 32 bytes
/// each, 64 in all. Many libraries return DER instead (a longer form starting 0x30), which
/// must be converted first.
typedef DeviceSigner = FutureOr<Uint8List> Function(Uint8List data);

/// A device's key: its public half, and a way to sign with its private half.
///
/// The Dart SDK has no P-256 and this package takes no dependency, so the signing is yours to
/// supply, from whatever holds the private key (a key-store plugin, or a cryptography
/// package). Everything else about a proof is made here.
final class DeviceKey {
  /// A device key from the public key's affine coordinates, 32 bytes each, big-endian (an
  /// uncompressed public key is `0x04`, then [x], then [y]).
  DeviceKey({required Uint8List x, required Uint8List y, required this.sign})
      : x = _coordinate(x, 'x'),
        y = _coordinate(y, 'y');

  /// A device key from the public key's coordinates as base64url, as a JWK has them.
  factory DeviceKey.fromBase64Url({
    required String x,
    required String y,
    required DeviceSigner sign,
  }) =>
      DeviceKey(x: _decoded(x, 'x'), y: _decoded(y, 'y'), sign: sign);

  /// The public key's x coordinate, base64url without padding.
  final String x;

  /// The public key's y coordinate, base64url without padding.
  final String y;

  /// Signs with the private key. See [DeviceSigner].
  final DeviceSigner sign;

  /// The public key as a JWK with exactly `kty`, `crv`, `x` and `y`.
  Map<String, String> get publicJwk =>
      {'kty': 'EC', 'crv': 'P-256', 'x': x, 'y': y};

  /// What your server passes as `deviceKey` when it creates the publishable key: the RFC 7638
  /// SHA-256 thumbprint of the public key. Not a secret.
  // RFC 7638: the required members in this order, with no whitespace.
  late final String thumbprint = base64UrlNoPadding(
      sha256(utf8.encode('{"crv":"P-256","kty":"EC","x":"$x","y":"$y"}')));

  static String _coordinate(Uint8List bytes, String name) {
    if (bytes.length != 32) {
      throw ArgumentError.value(
          bytes.length, name, 'a P-256 coordinate is 32 bytes, not');
    }
    return base64UrlNoPadding(bytes);
  }

  static Uint8List _decoded(String text, String name) {
    try {
      return base64Url.decode(base64Url.normalize(text));
    } on FormatException {
      throw ArgumentError.value(text, name, 'is not base64url');
    }
  }

  @override
  String toString() => 'DeviceKey($thumbprint)';
}

/// Base64url without padding, as JWS and JWK spell it.
String base64UrlNoPadding(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

final _secureRandom = Random.secure();

/// A proof that this device is making this request with this publishable key: the `DPoP`
/// header's value. A new one for every request; the API accepts one for about a minute.
Future<String> deviceProof(
  DeviceKey device, {
  required String method,
  required Uri url,
  required String publishableKey,
}) async {
  String part(Object value) =>
      base64UrlNoPadding(utf8.encode(jsonEncode(value)));
  final signed = '${part({
        'typ': 'dpop+jwt',
        'alg': 'ES256',
        'jwk': device.publicJwk
      })}.${part({
        'jti': base64UrlNoPadding(
            [for (var i = 0; i < 16; i++) _secureRandom.nextInt(256)]),
        'htm': method,
        // The address without its query or fragment.
        'htu': '${url.origin}${url.path}',
        'iat': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'ath': base64UrlNoPadding(sha256(utf8.encode(publishableKey))),
      })}';
  // What the signer throws is the caller's own (a key store's refusal, say) and passes on.
  final signature = await device.sign(utf8.encode(signed));

  if (signature.length != 64) {
    // Caught here because the API could only answer that the key is not allowed, which says
    // nothing about why.
    throw configurationException(
        'The device key\'s sign function returned ${signature.length} bytes. An ES256 '
        'signature is r then s, 32 bytes each, 64 in all'
        '${signature.isNotEmpty && signature.first == 0x30 ? '; this one looks like DER, which must be converted' : ''}.');
  }
  return '$signed.${base64UrlNoPadding(signature)}';
}
