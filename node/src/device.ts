/*
 * Device keys: what locks a publishable key to one browser or device.
 *
 * The device makes a P-256 key pair whose private half cannot be read out, even by the page
 * that made it. Its thumbprint goes to your server, which asks for a publishable key locked
 * to it (`deviceKey`). Each request then carries a short proof signed by the private half
 * (the `DPoP` header of RFC 9449), so a copy of the publishable key is useless elsewhere.
 */

/** A `CryptoKeyPair`, spelled out so this compiles without the browser's type library. */
export interface DeviceKeyPair {
  publicKey: CryptoKey;
  privateKey: CryptoKey;
}

/** A device's key pair and the thumbprint that names it. Make one with `createDeviceKey`. */
export interface DeviceKey {
  /**
   * What your server passes as `deviceKey` when it creates the publishable key: the RFC 7638
   * SHA-256 thumbprint of the public key. Not a secret.
   */
  readonly thumbprint: string;
  /**
   * The pair itself. It can be kept in IndexedDB as it is (a `CryptoKeyPair` can be stored
   * there without its private key ever being readable) and given back to `deviceKeyFrom`.
   */
  readonly keyPair: DeviceKeyPair;
  /** The public key as a JWK with exactly `kty`, `crv`, `x` and `y`. */
  readonly publicJwk: { kty: "EC"; crv: "P-256"; x: string; y: string };
}

function subtle(): SubtleCrypto {
  const found = (globalThis as { crypto?: { subtle?: SubtleCrypto } }).crypto?.subtle;

  if (!found) {
    throw new Error(
      "Device keys need Web Crypto (crypto.subtle), which this runtime does not have. " +
        "Browsers have it on https pages; Node.js has it from version 20.",
    );
  }

  return found;
}

const encoder = new TextEncoder();

/** Base64url without padding, with no `Buffer`: this runs in browsers. */
export function base64url(bytes: ArrayBuffer | Uint8Array): string {
  const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let binary = "";

  for (const byte of view) binary += String.fromCharCode(byte);

  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

const sha256 = async (text: string) =>
  base64url(await subtle().digest("SHA-256", encoder.encode(text)));

/**
 * Makes a new device key. The private key is not extractable: it can sign, and nothing can
 * read it. Keep `keyPair` (in IndexedDB) to use the same device key next time.
 */
export async function createDeviceKey(): Promise<DeviceKey> {
  return deviceKeyFrom(
    (await subtle().generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, [
      "sign",
      "verify",
    ])) as DeviceKeyPair,
  );
}

/** The device key for a pair made earlier by `createDeviceKey` and kept. */
export async function deviceKeyFrom(keyPair: DeviceKeyPair): Promise<DeviceKey> {
  const jwk = await subtle().exportKey("jwk", keyPair.publicKey);

  if (jwk.kty !== "EC" || jwk.crv !== "P-256" || !jwk.x || !jwk.y) {
    throw new TypeError("A device key must be an ECDSA P-256 key pair.");
  }

  const publicJwk = { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y } as const;

  return {
    keyPair,
    publicJwk,
    // RFC 7638: the required members in this order, with no whitespace.
    thumbprint: await sha256(
      `{"crv":"P-256","kty":"EC","x":"${publicJwk.x}","y":"${publicJwk.y}"}`,
    ),
  };
}

/**
 * A proof that this device is making this request with this publishable key: the `DPoP`
 * header's value. A new one for every request; the API accepts one for about a minute.
 */
export async function deviceProof(
  device: DeviceKey,
  request: { method: string; url: string; publishableKey: string },
): Promise<string> {
  const address = new URL(request.url);
  const part = (value: object) => base64url(encoder.encode(JSON.stringify(value)));
  const signed = `${part({ typ: "dpop+jwt", alg: "ES256", jwk: device.publicJwk })}.${part({
    jti: base64url(globalThis.crypto.getRandomValues(new Uint8Array(16))),
    htm: request.method,
    // The address without its query or fragment.
    htu: `${address.origin}${address.pathname}`,
    iat: Math.floor(Date.now() / 1000),
    ath: await sha256(request.publishableKey),
  })}`;
  // Web Crypto signs ECDSA as r then s, 64 bytes, which is the form a JWS wants.
  const signature = await subtle().sign(
    { name: "ECDSA", hash: "SHA-256" },
    device.keyPair.privateKey,
    encoder.encode(signed),
  );

  return `${signed}.${base64url(signature)}`;
}
