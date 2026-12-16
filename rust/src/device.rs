//! Device keys: what locks a publishable key to one device.
//!
//! The device holds a P-256 key pair, ideally in its keystore where the private half cannot be
//! read out. The public key's thumbprint goes to your server, which asks for a publishable key
//! locked to it. Each request then carries a short proof signed by the private half (the `DPoP`
//! header of RFC 9449), so a copy of the publishable key is useless anywhere else.
//!
//! This crate does everything but the signature itself: Rust's standard library has no P-256,
//! and the key may live where only the platform can sign with it.

use std::fmt;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::BoxError;

type Signer = Arc<dyn Fn(&[u8]) -> Result<[u8; 64], BoxError> + Send + Sync>;

/// A device's P-256 public key and a way to sign with its private key.
///
/// ```
/// use detoxify_sh::DeviceKey;
///
/// # let (x, y) = ([1u8; 32], [2u8; 32]);
/// # fn sign_with_the_keystore(message: &[u8]) -> Result<[u8; 64], std::io::Error> { Ok([0; 64]) }
/// // x and y are the public key's coordinates. The closure signs the bytes it is given with
/// // ECDSA over SHA-256 and returns r then s, 32 bytes each (not DER).
/// let device = DeviceKey::new(x, y, |message| sign_with_the_keystore(message));
///
/// // Send this to your server, which passes it as `device_key` when it mints the key.
/// println!("{}", device.thumbprint());
/// ```
#[derive(Clone)]
pub struct DeviceKey {
    x: String,
    y: String,
    thumbprint: String,
    sign: Signer,
}

impl DeviceKey {
    /// A device key from its public key's affine coordinates, big-endian, and a function that
    /// signs a message with the private key: ECDSA with SHA-256 over the bytes given (the
    /// function hashes them, as a signing API normally does), answered as `r` then `s`, 32
    /// bytes each. A DER signature is refused by the API. An error the function returns is the
    /// call's error ([`Error::Callback`](crate::Error::Callback)).
    pub fn new<F, E>(x: [u8; 32], y: [u8; 32], sign: F) -> Self
    where
        F: Fn(&[u8]) -> Result<[u8; 64], E> + Send + Sync + 'static,
        E: Into<BoxError>,
    {
        let (x, y) = (base64url(&x), base64url(&y));
        // RFC 7638: the required members in this order, with no whitespace.
        let thumbprint = base64url(&sha256(
            format!(r#"{{"crv":"P-256","kty":"EC","x":"{x}","y":"{y}"}}"#).as_bytes(),
        ));

        Self {
            x,
            y,
            thumbprint,
            sign: Arc::new(move |message| sign(message).map_err(Into::into)),
        }
    }

    /// The same, from the public key as an uncompressed SEC1 point: 65 bytes, `0x04` then `x`
    /// then `y`, which is how most keystores and libraries export one. `None` for anything
    /// else.
    pub fn from_sec1_bytes<F, E>(point: &[u8], sign: F) -> Option<Self>
    where
        F: Fn(&[u8]) -> Result<[u8; 64], E> + Send + Sync + 'static,
        E: Into<BoxError>,
    {
        let [4, coordinates @ ..] = point else {
            return None;
        };
        let (x, y) = coordinates.split_at_checked(32)?;

        Some(Self::new(x.try_into().ok()?, y.try_into().ok()?, sign))
    }

    /// What your server passes as `device_key` when it mints the publishable key: the RFC 7638
    /// SHA-256 thumbprint of the public key. Not a secret.
    pub fn thumbprint(&self) -> &str {
        &self.thumbprint
    }

    /// A proof that this device is making this request with this publishable key: the `DPoP`
    /// header's value. A new one for every request; the API accepts one for about a minute.
    pub(crate) fn proof(
        &self,
        method: &str,
        url: &str,
        publishable_key: &str,
    ) -> Result<String, BoxError> {
        // Written by hand: x and y are base64url, which needs no escaping.
        let header = format!(
            r#"{{"typ":"dpop+jwt","alg":"ES256","jwk":{{"kty":"EC","crv":"P-256","x":"{}","y":"{}"}}}}"#,
            self.x, self.y
        );
        let payload = serde_json::json!({
            "jti": unique_id(),
            "htm": method,
            "htu": url,
            "iat": SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |since| since.as_secs()),
            "ath": base64url(&sha256(publishable_key.as_bytes())),
        });
        let signed = format!(
            "{}.{}",
            base64url(header.as_bytes()),
            base64url(payload.to_string().as_bytes())
        );
        let signature = (self.sign)(signed.as_bytes())?;

        Ok(format!("{signed}.{}", base64url(&signature)))
    }
}

impl fmt::Debug for DeviceKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeviceKey")
            .field("thumbprint", &self.thumbprint)
            .finish_non_exhaustive()
    }
}

/// A proof's `jti`. It only has to differ from every other proof's, not be secret, so the
/// standard library is enough: each `RandomState` is seeded differently, and the count and the
/// time separate two made in one process.
fn unique_id() -> String {
    use std::hash::{BuildHasher, Hasher};

    static COUNT: AtomicU64 = AtomicU64::new(0);
    let count = COUNT.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_nanos());
    let half = |salt: u8| {
        let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();

        hasher.write_u8(salt);
        hasher.write_u64(count);
        hasher.write_u128(nanos);
        hasher.finish().to_be_bytes()
    };

    base64url(&[half(0), half(1)].concat())
}

/// Base64url without padding (RFC 4648, section 5).
pub(crate) fn base64url(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut text = String::with_capacity(bytes.len().div_ceil(3) * 4);

    for chunk in bytes.chunks(3) {
        let group = chunk
            .iter()
            .enumerate()
            .fold(0u32, |group, (index, &byte)| {
                group | (u32::from(byte) << (16 - 8 * index))
            });

        // Three bytes make four characters; one makes two and two make three.
        for index in 0..=chunk.len() {
            text.push(ALPHABET[((group >> (18 - 6 * index)) & 63) as usize] as char);
        }
    }

    text
}

/// SHA-256 (FIPS 180-4). Here because the thumbprint and each proof need it, and a dependency
/// for two hashes of a few dozen bytes is not worth what it costs everyone who never uses a
/// device key.
pub(crate) fn sha256(message: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut state: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    // The message, a 1 bit, zeros to 8 bytes short of a block, then its length in bits.
    let mut padded = message.to_vec();

    padded.push(0x80);
    padded.resize((message.len() + 9).div_ceil(64) * 64 - 8, 0);
    padded.extend_from_slice(&(message.len() as u64 * 8).to_be_bytes());

    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];

        for (word, bytes) in w.iter_mut().zip(block.chunks_exact(4)) {
            *word = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        }
        for t in 16..64 {
            let s0 = w[t - 15].rotate_right(7) ^ w[t - 15].rotate_right(18) ^ (w[t - 15] >> 3);
            let s1 = w[t - 2].rotate_right(17) ^ w[t - 2].rotate_right(19) ^ (w[t - 2] >> 10);

            w[t] = w[t - 16]
                .wrapping_add(s0)
                .wrapping_add(w[t - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;

        for t in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let choose = (e & f) ^ (!e & g);
            let first = h
                .wrapping_add(s1)
                .wrapping_add(choose)
                .wrapping_add(K[t])
                .wrapping_add(w[t]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let majority = (a & b) ^ (a & c) ^ (b & c);
            let second = s0.wrapping_add(majority);

            (h, g, f, e, d, c, b, a) = (
                g,
                f,
                e,
                d.wrapping_add(first),
                c,
                b,
                a,
                first.wrapping_add(second),
            );
        }
        for (word, added) in state.iter_mut().zip([a, b, c, d, e, f, g, h]) {
            *word = word.wrapping_add(added);
        }
    }
    let mut digest = [0; 32];

    for (bytes, word) in digest.chunks_exact_mut(4).zip(state) {
        bytes.copy_from_slice(&word.to_be_bytes());
    }

    digest
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;
    use std::convert::Infallible;

    use super::*;

    fn hex(bytes: &[u8]) -> String {
        let mut text = String::with_capacity(bytes.len() * 2);

        for byte in bytes {
            text.push_str(&format!("{byte:02x}"));
        }
        text
    }

    #[test]
    fn sha256_matches_the_standard_vectors() {
        for (message, digest) in [
            (
                &b""[..],
                "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            ),
            (
                b"abc",
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            ),
            (
                b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
                "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
            ),
            (
                b"abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
                "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1",
            ),
        ] {
            assert_eq!(hex(&sha256(message)), digest);
        }
        assert_eq!(
            hex(&sha256(&vec![b'a'; 1_000_000])),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );
        // Every padding length around a block's end.
        assert_eq!(
            hex(&sha256(&[b'a'; 55])),
            "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"
        );
        assert_eq!(
            hex(&sha256(&[b'a'; 56])),
            "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"
        );
        assert_eq!(
            hex(&sha256(&[b'a'; 64])),
            "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"
        );
    }

    #[test]
    fn base64url_matches_the_standard_vectors_without_padding() {
        for (bytes, text) in [
            (&b""[..], ""),
            (b"f", "Zg"),
            (b"fo", "Zm8"),
            (b"foo", "Zm9v"),
            (b"foob", "Zm9vYg"),
            (b"fooba", "Zm9vYmE"),
            (b"foobar", "Zm9vYmFy"),
            (&[0xfb, 0xff], "-_8"),
        ] {
            assert_eq!(base64url(bytes), text);
        }
    }

    /// The conformance runner checks a real key's thumbprint against the server's own
    /// reckoning; this pins the exact text that is hashed.
    #[test]
    fn the_thumbprint_hashes_the_required_members_in_order() {
        let device = DeviceKey::new([0x11; 32], [0x22; 32], |_| Ok::<_, Infallible>([0; 64]));
        let x = base64url(&[0x11; 32]);
        let y = base64url(&[0x22; 32]);

        assert_eq!(
            device.thumbprint(),
            base64url(&sha256(
                format!(r#"{{"crv":"P-256","kty":"EC","x":"{x}","y":"{y}"}}"#).as_bytes()
            ))
        );
        assert_eq!(device.thumbprint().len(), 43);
    }

    #[test]
    fn a_sec1_point_must_be_uncompressed_and_whole() {
        let sign = |_: &[u8]| Ok::<_, Infallible>([0; 64]);
        let mut point = vec![4];

        point.extend([0x11; 32]);
        point.extend([0x22; 32]);
        assert_eq!(
            DeviceKey::from_sec1_bytes(&point, sign)
                .unwrap()
                .thumbprint(),
            DeviceKey::new([0x11; 32], [0x22; 32], sign).thumbprint()
        );
        assert!(DeviceKey::from_sec1_bytes(&point[..64], sign).is_none());
        point[0] = 2;
        assert!(DeviceKey::from_sec1_bytes(&point, sign).is_none());
        assert!(DeviceKey::from_sec1_bytes(&[], sign).is_none());
    }

    #[test]
    fn a_proof_is_three_parts_signed_over_the_first_two() {
        let device = DeviceKey::new([0x11; 32], [0x22; 32], |message| {
            // Stands in for a signature: the test only needs to see what was signed.
            let mut signature = [0; 64];

            signature[..32].copy_from_slice(&sha256(message));
            Ok::<_, Infallible>(signature)
        });
        let proof = device
            .proof(
                "POST",
                "https://api.example.test/v1/analyze",
                "dtxp_example",
            )
            .unwrap();
        let parts: Vec<&str> = proof.split('.').collect();
        let mut expected = [0; 64];

        expected[..32].copy_from_slice(&sha256(format!("{}.{}", parts[0], parts[1]).as_bytes()));
        assert_eq!(parts.len(), 3);
        assert_eq!(parts[2], base64url(&expected));
        assert!(
            !format!("{device:?}").contains("dtxp_"),
            "nothing of a key is kept"
        );
    }

    #[test]
    fn every_proof_has_an_id_of_its_own() {
        let ids: HashSet<String> = (0..1000).map(|_| unique_id()).collect();

        assert_eq!(ids.len(), 1000);
    }

    #[test]
    fn a_signer_that_fails_is_the_proofs_error() {
        let device = DeviceKey::new([1; 32], [2; 32], |_| {
            Err::<[u8; 64], _>(std::io::Error::other("the keystore is locked"))
        });
        let error = device
            .proof("POST", "https://api.example.test/v1/analyze", "dtxp_x")
            .unwrap_err();

        assert_eq!(error.to_string(), "the keystore is locked");
    }
}
