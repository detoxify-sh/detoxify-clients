// Makes device keys for the tests the way an app without a key store would: a P-256 pair from
// a cryptography package, which the client is given only the public half of and a function
// that signs.
import 'dart:math';
import 'dart:typed_data';

import 'package:detoxify_sh/detoxify_sh.dart';
import 'package:pointycastle/export.dart';

/// A whole number as 32 big-endian bytes, as a coordinate and each half of a signature are.
Uint8List bytes32(BigInt value) => Uint8List.fromList([
      for (var i = 31; i >= 0; i--)
        ((value >> (8 * i)) & BigInt.from(0xff)).toInt()
    ]);

/// A new P-256 key pair.
({ECPublicKey public, ECPrivateKey private}) newKeyPair() {
  final seed = Random.secure();
  final random = FortunaRandom()
    ..seed(KeyParameter(
        Uint8List.fromList([for (var i = 0; i < 32; i++) seed.nextInt(256)])));
  final pair = (ECKeyGenerator()
        ..init(ParametersWithRandom(
            ECKeyGeneratorParameters(ECCurve_secp256r1()), random)))
      .generateKeyPair();
  return (
    public: pair.publicKey as ECPublicKey,
    private: pair.privateKey as ECPrivateKey
  );
}

/// The ES256 signature of [data] as r then s, 64 bytes.
Uint8List signEs256(ECPrivateKey key, Uint8List data) {
  // The deterministic form (RFC 6979), which needs no random source of its own.
  final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
    ..init(true, PrivateKeyParameter<ECPrivateKey>(key));
  final signature = signer.generateSignature(data) as ECSignature;
  return Uint8List.fromList([...bytes32(signature.r), ...bytes32(signature.s)]);
}

/// A device key for a new pair.
DeviceKey newDeviceKey() {
  final pair = newKeyPair();
  return DeviceKey(
    x: bytes32(pair.public.Q!.x!.toBigInteger()!),
    y: bytes32(pair.public.Q!.y!.toBigInteger()!),
    sign: (data) async => signEs256(pair.private, data),
  );
}
