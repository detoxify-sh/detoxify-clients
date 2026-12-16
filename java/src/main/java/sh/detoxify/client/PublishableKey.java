package sh.detoxify.client;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Objects;

/**
 * A publishable key, as {@link Detoxify#createPublishableKey(PublishableKeyOptions)} returns
 * it. Send {@link #getKey()} to the app; the rest says what the key was locked to.
 */
public final class PublishableKey {
  private final String id;
  private final String key;
  private final String expiresAt;
  private final List<String> allowedOrigins;
  private final String deviceKey;
  private final Long maxUnits;
  private final String label;

  public PublishableKey(
      String id,
      String key,
      String expiresAt,
      List<String> allowedOrigins,
      String deviceKey,
      Long maxUnits,
      String label) {
    this.id = Objects.requireNonNull(id, "id");
    this.key = Objects.requireNonNull(key, "key");
    this.expiresAt = Objects.requireNonNull(expiresAt, "expiresAt");
    this.allowedOrigins =
        allowedOrigins == null
            ? null
            : Collections.unmodifiableList(new ArrayList<>(allowedOrigins));
    this.deviceKey = deviceKey;
    this.maxUnits = maxUnits;
    this.label = label;
  }

  /** The key's id, which its usage is listed under. Not a credential. */
  public String getId() {
    return id;
  }

  /** The key itself ({@code dtxp_…}): what you send to the app. */
  public String getKey() {
    return key;
  }

  /**
   * When the key stops working, as the API wrote it (ISO 8601, which {@link
   * java.time.Instant#parse} reads).
   */
  public String getExpiresAt() {
    return expiresAt;
  }

  /** The origins the key may be used from, or null if it is not locked to any. */
  public List<String> getAllowedOrigins() {
    return allowedOrigins;
  }

  /** The thumbprint of the device key it is locked to, or null if it is not locked to one. */
  public String getDeviceKey() {
    return deviceKey;
  }

  /** The most units the key may use in its life, or null if it has no cap of its own. */
  public Long getMaxUnits() {
    return maxUnits;
  }

  /** Your own name for whoever the key is for, or null. */
  public String getLabel() {
    return label;
  }

  @Override
  public boolean equals(Object other) {
    if (!(other instanceof PublishableKey)) return false;
    PublishableKey that = (PublishableKey) other;

    return id.equals(that.id)
        && key.equals(that.key)
        && expiresAt.equals(that.expiresAt)
        && Objects.equals(allowedOrigins, that.allowedOrigins)
        && Objects.equals(deviceKey, that.deviceKey)
        && Objects.equals(maxUnits, that.maxUnits)
        && Objects.equals(label, that.label);
  }

  @Override
  public int hashCode() {
    return Objects.hash(id, key, expiresAt, allowedOrigins, deviceKey, maxUnits, label);
  }

  // Without the key: this is what ends up in a log line, and the key is a credential.
  @Override
  public String toString() {
    return "PublishableKey{id="
        + id
        + ", expiresAt="
        + expiresAt
        + ", allowedOrigins="
        + allowedOrigins
        + ", deviceKey="
        + deviceKey
        + ", maxUnits="
        + maxUnits
        + ", label="
        + label
        + "}";
  }
}
