package sh.detoxify.client;

import java.math.BigInteger;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.AlgorithmParameters;
import java.security.GeneralSecurityException;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.SecureRandom;
import java.security.Signature;
import java.security.interfaces.ECPublicKey;
import java.security.spec.ECGenParameterSpec;
import java.security.spec.ECParameterSpec;
import java.util.Base64;
import java.util.Objects;

/**
 * A device key: what locks a publishable key to one device.
 *
 * <p>The device holds a P-256 key pair. Its {@link #thumbprint()} goes to your server, which
 * asks for a publishable key locked to it ({@link
 * PublishableKeyOptions.Builder#deviceKey(String)}). Each request then carries a short proof
 * signed by the private key (the {@code DPoP} header of RFC 9449), so a copy of the publishable
 * key is useless anywhere else.
 *
 * <p>{@link #generate()} makes a pair that lives in memory, and is gone when the process ends.
 * To keep one device key, hold the pair in a key store and use {@link #of(KeyPair)} or {@link
 * #of(PrivateKey, ECPublicKey)}. Only the private key's ability to sign is used, never its
 * bytes, so a key that cannot be exported (a hardware-backed key store, a smart card) works.
 *
 * <p>Immutable, and safe to share between threads.
 */
public final class DeviceKey {
  private static final Base64.Encoder BASE64URL = Base64.getUrlEncoder().withoutPadding();
  private static final SecureRandom RANDOM = new SecureRandom();

  /** The length of a P-256 coordinate, and of each half of a signature, in bytes. */
  private static final int FIELD_BYTES = 32;

  private final PrivateKey privateKey;
  /** The public key as a JWK with exactly kty, crv, x and y. */
  private final String publicJwk;
  private final String thumbprint;

  private DeviceKey(PrivateKey privateKey, ECPublicKey publicKey) {
    Objects.requireNonNull(privateKey, "privateKey");
    Objects.requireNonNull(publicKey, "publicKey");
    if (!isP256(publicKey.getParams())) {
      throw new IllegalArgumentException("A device key must be an EC P-256 (secp256r1) key pair.");
    }
    String x = BASE64URL.encodeToString(coordinate(publicKey.getW().getAffineX()));
    String y = BASE64URL.encodeToString(coordinate(publicKey.getW().getAffineY()));

    this.privateKey = privateKey;
    this.publicJwk = "{\"kty\":\"EC\",\"crv\":\"P-256\",\"x\":\"" + x + "\",\"y\":\"" + y + "\"}";
    // RFC 7638: the required members in this order, with no whitespace.
    this.thumbprint =
        sha256("{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"" + x + "\",\"y\":\"" + y + "\"}");
  }

  /** A new device key, held in memory only. */
  public static DeviceKey generate() {
    try {
      KeyPairGenerator generator = KeyPairGenerator.getInstance("EC");

      generator.initialize(new ECGenParameterSpec("secp256r1"));
      return of(generator.generateKeyPair());
    } catch (GeneralSecurityException e) {
      throw new IllegalStateException("This Java runtime cannot make a P-256 key pair.", e);
    }
  }

  /**
   * The device key for a pair you keep, in a key store for one.
   *
   * @throws IllegalArgumentException if it is not an EC P-256 pair
   */
  public static DeviceKey of(KeyPair keyPair) {
    Objects.requireNonNull(keyPair, "keyPair");
    if (!(keyPair.getPublic() instanceof ECPublicKey)) {
      throw new IllegalArgumentException("A device key must be an EC P-256 (secp256r1) key pair.");
    }
    return new DeviceKey(keyPair.getPrivate(), (ECPublicKey) keyPair.getPublic());
  }

  /**
   * The device key for a private key that can sign ({@code SHA256withECDSA}) and its public
   * half, as a key store hands them out: the private key's own bytes are never asked for.
   *
   * @throws IllegalArgumentException if the public key is not on P-256
   */
  public static DeviceKey of(PrivateKey privateKey, ECPublicKey publicKey) {
    return new DeviceKey(privateKey, publicKey);
  }

  /**
   * What your server passes as {@code deviceKey} when it creates the publishable key: the RFC
   * 7638 SHA-256 thumbprint of the public key. Not a secret.
   */
  public String thumbprint() {
    return thumbprint;
  }

  // The thumbprint names the key; nothing of the private key is shown.
  @Override
  public String toString() {
    return "DeviceKey{thumbprint=" + thumbprint + "}";
  }

  /**
   * A proof that this device is making this request with this publishable key: the {@code DPoP}
   * header's value. A new one for every request; the API accepts one for about a minute.
   */
  String proof(String method, URI url, String publishableKey) throws GeneralSecurityException {
    byte[] id = new byte[16];

    RANDOM.nextBytes(id);
    String header = "{\"typ\":\"dpop+jwt\",\"alg\":\"ES256\",\"jwk\":" + publicJwk + "}";
    String payload =
        "{\"jti\":"
            + Json.quote(BASE64URL.encodeToString(id))
            + ",\"htm\":"
            + Json.quote(method)
            // The address without its query or fragment.
            + ",\"htu\":"
            + Json.quote(url.getScheme() + "://" + url.getRawAuthority() + url.getRawPath())
            + ",\"iat\":"
            + System.currentTimeMillis() / 1000
            + ",\"ath\":"
            + Json.quote(sha256(publishableKey))
            + "}";
    String signed = part(header) + "." + part(payload);
    // Asked for in DER and converted here: the form a JWS wants (SHA256withECDSAinP1363Format)
    // is one that key stores holding a key that cannot be exported often do not offer.
    Signature signature = Signature.getInstance("SHA256withECDSA");

    signature.initSign(privateKey);
    signature.update(signed.getBytes(StandardCharsets.US_ASCII));
    return signed + "." + BASE64URL.encodeToString(rThenS(signature.sign()));
  }

  private static String part(String json) {
    return BASE64URL.encodeToString(json.getBytes(StandardCharsets.UTF_8));
  }

  private static String sha256(String text) {
    try {
      return BASE64URL.encodeToString(
          MessageDigest.getInstance("SHA-256").digest(text.getBytes(StandardCharsets.UTF_8)));
    } catch (GeneralSecurityException e) {
      // Every Java runtime is required to have SHA-256.
      throw new IllegalStateException(e);
    }
  }

  private static boolean isP256(ECParameterSpec params) {
    try {
      AlgorithmParameters named = AlgorithmParameters.getInstance("EC");

      named.init(new ECGenParameterSpec("secp256r1"));
      ECParameterSpec p256 = named.getParameterSpec(ECParameterSpec.class);

      return params != null
          && params.getCurve().equals(p256.getCurve())
          && params.getGenerator().equals(p256.getGenerator())
          && params.getOrder().equals(p256.getOrder());
    } catch (GeneralSecurityException e) {
      throw new IllegalStateException("This Java runtime does not have the P-256 curve.", e);
    }
  }

  /** A coordinate as exactly 32 big-endian bytes, which is what a JWK holds. */
  private static byte[] coordinate(BigInteger value) {
    return fixed(value.toByteArray());
  }

  /**
   * A big-endian number as exactly 32 bytes: BigInteger and DER both write a zero byte in front
   * of a number whose top bit is set, and neither pads a short one.
   */
  private static byte[] fixed(byte[] number) {
    int start = 0;

    while (start < number.length - 1 && number[start] == 0) start++;
    int length = number.length - start;

    if (length > FIELD_BYTES) throw new IllegalArgumentException("Not a P-256 number.");
    byte[] out = new byte[FIELD_BYTES];

    System.arraycopy(number, start, out, FIELD_BYTES - length, length);
    return out;
  }

  /**
   * An ECDSA signature as r then s, 32 bytes each, from the DER form Java signs in: SEQUENCE {
   * INTEGER r, INTEGER s }.
   */
  static byte[] rThenS(byte[] der) {
    try {
      int at = 0;

      if (der[at++] != 0x30) throw new IllegalArgumentException("Not a DER signature.");
      // The sequence's length: one byte, or 0x81 and then one byte.
      if ((der[at++] & 0x80) != 0) at++;
      byte[] out = new byte[2 * FIELD_BYTES];

      for (int half = 0; half < 2; half++) {
        if (der[at++] != 0x02) throw new IllegalArgumentException("Not a DER signature.");
        int length = der[at++] & 0xff;
        byte[] number = new byte[length];

        System.arraycopy(der, at, number, 0, length);
        at += length;
        System.arraycopy(fixed(number), 0, out, half * FIELD_BYTES, FIELD_BYTES);
      }
      return out;
    } catch (IndexOutOfBoundsException e) {
      throw new IllegalArgumentException("Not a DER signature.", e);
    }
  }
}
