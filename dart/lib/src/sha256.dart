import 'dart:typed_data';

// SHA-256 (FIPS 180-4), here because the Dart SDK has none outside `dart:io`'s private parts
// and this package takes no dependency. It hashes short things: a device key's thumbprint,
// the publishable key a proof is for, a cache key, a result's id and a webhook's delivery. It
// is not written for speed.

const _k = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

const _mask = 0xffffffff;

int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & _mask;

/// The SHA-256 digest of [data], 32 bytes.
Uint8List sha256(List<int> data) {
  // The message, a 1 bit, zeros to 8 bytes short of a block, then its length in bits.
  final length = data.length;
  final padded = Uint8List(((length + 8) ~/ 64 + 1) * 64)
    ..setRange(0, length, data);
  padded[length] = 0x80;
  final view = ByteData.sublistView(padded);
  // The length in two halves, by division: a shift past 32 bits is not portable.
  view.setUint32(padded.length - 8, (length ~/ 0x20000000) & _mask);
  view.setUint32(padded.length - 4, (length * 8) & _mask);

  final h = Uint32List.fromList(const [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]);
  final w = Uint32List(64);

  for (var block = 0; block < padded.length; block += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = view.getUint32(block + t * 4);
    }
    for (var t = 16; t < 64; t++) {
      final a = w[t - 15];
      final b = w[t - 2];
      final s0 = _rotr(a, 7) ^ _rotr(a, 18) ^ (a >>> 3);
      final s1 = _rotr(b, 17) ^ _rotr(b, 19) ^ (b >>> 10);
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & _mask;
    }

    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];

    for (var t = 0; t < 64; t++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & _mask) & g);
      final t1 = (hh + s1 + ch + _k[t] + w[t]) & _mask;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & _mask;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & _mask;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & _mask;
    }

    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
    h[5] += f;
    h[6] += g;
    h[7] += hh;
  }

  final digest = ByteData(32);
  for (var i = 0; i < 8; i++) {
    digest.setUint32(i * 4, h[i]);
  }
  return digest.buffer.asUint8List();
}

/// HMAC-SHA256 (RFC 2104) of [message] under [key], 32 bytes. Here for the same reason as
/// [sha256]: the SDK has none.
Uint8List hmacSha256(List<int> key, List<int> message) {
  const block = 64;
  // A key longer than a block is hashed first; a shorter one is padded with zeros.
  final padded = Uint8List(block)
    ..setRange(
      0,
      key.length > block ? 32 : key.length,
      key.length > block ? sha256(key) : key,
    );
  final inner = Uint8List(block + message.length);
  final outer = Uint8List(block + 32);

  for (var i = 0; i < block; i++) {
    inner[i] = padded[i] ^ 0x36;
    outer[i] = padded[i] ^ 0x5c;
  }
  inner.setRange(block, inner.length, message);
  outer.setRange(block, outer.length, sha256(inner));
  return sha256(outer);
}
