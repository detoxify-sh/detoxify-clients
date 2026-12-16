package detoxify

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/asn1"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/url"
	"time"
)

/*
 * Device keys: what locks a publishable key to one device.
 *
 * The device makes a P-256 key pair whose private half stays on it. Its thumbprint goes to
 * your server, which asks for a publishable key locked to it (PublishableKeyParams.DeviceKey).
 * Each request then carries a short proof signed by the private half (the DPoP header of
 * RFC 9449), so a copy of the publishable key is useless anywhere else.
 */

// DeviceKey is a device's key pair and the thumbprint that names it. Make one with
// NewDeviceKey, or with DeviceKeyFrom around a key kept elsewhere, and give it to the client
// with WithDeviceKey.
type DeviceKey struct {
	signer     crypto.Signer
	x, y       string
	thumbprint string
}

// NewDeviceKey makes a new device key, held in memory. To use the same device key next time,
// keep its Signer (an *ecdsa.PrivateKey) somewhere only this app can read and give it back
// to DeviceKeyFrom. Where the platform has a key store, prefer a key made inside it, which
// nothing can read out, and wrap that with DeviceKeyFrom.
func NewDeviceKey() (*DeviceKey, error) {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("detoxify: making a device key: %w", err)
	}
	return DeviceKeyFrom(private)
}

// DeviceKeyFrom returns the device key for a signer: an *ecdsa.PrivateKey, or a key in a
// platform key store or a hardware module that signs without giving up its private half. Its
// public key must be an *ecdsa.PublicKey on P-256, and its Sign must return the signature as
// ASN.1 DER, as crypto.Signer asks of ECDSA keys.
func DeviceKeyFrom(signer crypto.Signer) (*DeviceKey, error) {
	if signer == nil {
		return nil, errors.New("detoxify: a device key needs a signer")
	}
	public, ok := signer.Public().(*ecdsa.PublicKey)
	if !ok || public == nil || public.Curve != elliptic.P256() {
		return nil, errors.New("detoxify: a device key must be an ECDSA P-256 key")
	}
	// The uncompressed point, 0x04 then the two 32-byte coordinates. Going through crypto/ecdh
	// also refuses a point that is not on the curve.
	point, err := public.ECDH()
	if err != nil {
		return nil, fmt.Errorf("detoxify: a device key must be an ECDSA P-256 key: %w", err)
	}
	encoded := point.Bytes()
	x, y := base64url(encoded[1:33]), base64url(encoded[33:65])
	// RFC 7638: the required members in this order, with no whitespace.
	thumbprint := sha256.Sum256([]byte(`{"crv":"P-256","kty":"EC","x":"` + x + `","y":"` + y + `"}`))
	return &DeviceKey{signer: signer, x: x, y: y, thumbprint: base64url(thumbprint[:])}, nil
}

// Thumbprint is what your server passes as PublishableKeyParams.DeviceKey when it mints the
// publishable key: the RFC 7638 SHA-256 thumbprint of the public key. It is not a secret.
func (k *DeviceKey) Thumbprint() string { return k.thumbprint }

// Signer returns the signer the key was made from, so that a key from NewDeviceKey can be
// kept and given back to DeviceKeyFrom.
func (k *DeviceKey) Signer() crypto.Signer { return k.signer }

// proof returns a proof that this device is making this request with this publishable key:
// the DPoP header's value. A new one is made for every request; the API accepts one for about
// a minute.
func (k *DeviceKey) proof(method, address, publishableKey string, now time.Time) (string, error) {
	header, err := json.Marshal(map[string]any{
		"typ": "dpop+jwt",
		"alg": "ES256",
		"jwk": map[string]string{"kty": "EC", "crv": "P-256", "x": k.x, "y": k.y},
	})
	if err != nil {
		return "", err
	}
	id := make([]byte, 16)
	if _, err := rand.Read(id); err != nil {
		return "", err
	}
	keyHash := sha256.Sum256([]byte(publishableKey))
	payload, err := json.Marshal(map[string]any{
		"jti": base64url(id),
		"htm": method,
		"htu": withoutQuery(address),
		"iat": now.Unix(),
		"ath": base64url(keyHash[:]),
	})
	if err != nil {
		return "", err
	}
	signed := base64url(header) + "." + base64url(payload)

	digest := sha256.Sum256([]byte(signed))
	der, err := k.signer.Sign(rand.Reader, digest[:], crypto.SHA256)
	if err != nil {
		return "", err
	}
	// A crypto.Signer gives an ECDSA signature as ASN.1 DER; a JWS wants r then s, each as 32
	// bytes.
	var signature struct{ R, S *big.Int }
	if rest, err := asn1.Unmarshal(der, &signature); err != nil || len(rest) != 0 ||
		signature.R == nil || signature.S == nil ||
		signature.R.Sign() <= 0 || signature.S.Sign() <= 0 ||
		signature.R.BitLen() > 256 || signature.S.BitLen() > 256 {
		return "", errors.New("the device key's signature is not an ECDSA P-256 signature in ASN.1 DER")
	}
	raw := make([]byte, 64)
	signature.R.FillBytes(raw[:32])
	signature.S.FillBytes(raw[32:])
	return signed + "." + base64url(raw), nil
}

// withoutQuery is an address as the API compares it: scheme, host and path only.
func withoutQuery(address string) string {
	parsed, err := url.Parse(address)
	if err != nil {
		// The request itself then fails on the same address, and this is never sent.
		return address
	}
	parsed.User, parsed.RawQuery, parsed.ForceQuery, parsed.Fragment = nil, "", false, ""
	return parsed.String()
}

// Base64url without padding, as JWS and JWK thumbprints are written.
func base64url(bytes []byte) string {
	return base64.RawURLEncoding.EncodeToString(bytes)
}
