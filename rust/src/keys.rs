//! Publishable keys: what a server mints so that a browser or device can call the API without
//! ever holding the API key.

use std::fmt;

use serde::{Deserialize, Serialize};

/// Where the client runs. A client that is not told is in client mode when it is given a
/// publishable key, a way to fetch one or a device key, and in server mode otherwise.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Mode {
    /// On your server, with your API key.
    #[default]
    Server,
    /// In an app on someone's device, where an API key must never be, with a publishable key
    /// your server minted. The client then never reads `DETOXIFY_API_KEY`, refuses an API key
    /// wherever one is given to it, and cannot mint.
    Client,
}

/// What a publishable key is locked to. Every field is optional; one left `None` is not sent,
/// and the API applies its default.
///
/// ```
/// use detoxify_sh::PublishableKeyParams;
///
/// let params = PublishableKeyParams {
///     expires_in: Some(600),
///     max_units: Some(200),
///     ..Default::default()
/// };
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct PublishableKeyParams {
    /// Seconds until the key expires, 60 to 86400. The API's default is 3600.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_in: Option<u64>,
    /// Origins the key may be used from, such as `https://app.example.com` or
    /// `https://*.example.com`. Browsers enforce this; a program can send any origin, so also
    /// keep the key short-lived or capped.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub allowed_origins: Option<Vec<String>>,
    /// Locks the key to one device: the [`thumbprint`](crate::DeviceKey::thumbprint) of its
    /// device key.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_key: Option<String>,
    /// The most units the key may use in its life.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_units: Option<u64>,
    /// Your own name for whoever the key is for, shown beside its usage. No personal data.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

/// A publishable key, as `create_publishable_key` returns it.
#[derive(Clone, PartialEq, Eq)]
pub struct PublishableKey {
    /// The key's id, which its usage is listed under. Not a credential.
    pub id: String,
    /// The key itself (`dtxp_…`): what you send to the app.
    pub key: String,
    /// When it stops working, ISO 8601, as the API wrote it.
    pub expires_at: String,
    /// The origins it is locked to, if any.
    pub allowed_origins: Option<Vec<String>>,
    /// The thumbprint of the device key it is locked to, if any.
    pub device_key: Option<String>,
    /// The most units it may use, if capped.
    pub max_units: Option<u64>,
    /// The label it was given, if any.
    pub label: Option<String>,
}

impl fmt::Debug for PublishableKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // By hand, so a key does not reach a log by way of `{:?}`.
        f.debug_struct("PublishableKey")
            .field("id", &self.id)
            .field("expires_at", &self.expires_at)
            .field("allowed_origins", &self.allowed_origins)
            .field("device_key", &self.device_key)
            .field("max_units", &self.max_units)
            .field("label", &self.label)
            .finish_non_exhaustive()
    }
}

/// The API's answer to a mint. Without a string `id`, `publishable_key` and `expires_at` it
/// does not parse, which the caller reports as `unexpected_response`.
#[derive(Deserialize)]
pub(crate) struct MintedKey {
    id: String,
    publishable_key: String,
    expires_at: String,
    #[serde(default)]
    allowed_origins: Option<Vec<String>>,
    #[serde(default)]
    device_key: Option<String>,
    #[serde(default)]
    max_units: Option<u64>,
    #[serde(default)]
    label: Option<String>,
}

impl From<MintedKey> for PublishableKey {
    fn from(minted: MintedKey) -> Self {
        Self {
            id: minted.id,
            key: minted.publishable_key,
            expires_at: minted.expires_at,
            allowed_origins: minted.allowed_origins,
            device_key: minted.device_key,
            max_units: minted.max_units,
            label: minted.label,
        }
    }
}
