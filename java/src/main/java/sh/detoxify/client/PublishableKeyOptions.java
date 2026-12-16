package sh.detoxify.client;

import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * What a publishable key is locked to, for {@link
 * Detoxify#createPublishableKey(PublishableKeyOptions)}. Everything is optional: what is not
 * set is not sent, and the API applies its default. Immutable.
 *
 * <pre>{@code
 * PublishableKeyOptions.builder()
 *     .expiresIn(Duration.ofMinutes(10))
 *     .allowedOrigins("https://app.example.com")
 *     .maxUnits(200)
 *     .build();
 * }</pre>
 */
public final class PublishableKeyOptions {
  private static final PublishableKeyOptions DEFAULTS = builder().build();

  private final Duration expiresIn;
  private final List<String> allowedOrigins;
  private final String deviceKey;
  private final Long maxUnits;
  private final String label;

  private PublishableKeyOptions(Builder builder) {
    this.expiresIn = builder.expiresIn;
    this.allowedOrigins = builder.allowedOrigins;
    this.deviceKey = builder.deviceKey;
    this.maxUnits = builder.maxUnits;
    this.label = builder.label;
  }

  /** No locks beyond the API's default expiry. */
  public static PublishableKeyOptions defaults() {
    return DEFAULTS;
  }

  public static Builder builder() {
    return new Builder();
  }

  /** Null when not set. */
  public Duration getExpiresIn() {
    return expiresIn;
  }

  /** Null when not set. */
  public List<String> getAllowedOrigins() {
    return allowedOrigins;
  }

  /** Null when not set. */
  public String getDeviceKey() {
    return deviceKey;
  }

  /** Null when not set. */
  public Long getMaxUnits() {
    return maxUnits;
  }

  /** Null when not set. */
  public String getLabel() {
    return label;
  }

  /** The request's body: each lock that was set, under the API's name. */
  String toJson() {
    List<String> fields = new ArrayList<>();

    if (expiresIn != null) fields.add("\"expires_in\":" + expiresIn.getSeconds());
    if (allowedOrigins != null) {
      List<String> origins = new ArrayList<>();

      for (String origin : allowedOrigins) origins.add(Json.quote(origin));
      fields.add("\"allowed_origins\":[" + String.join(",", origins) + "]");
    }
    if (deviceKey != null) fields.add("\"device_key\":" + Json.quote(deviceKey));
    if (maxUnits != null) fields.add("\"max_units\":" + maxUnits);
    if (label != null) fields.add("\"label\":" + Json.quote(label));
    return "{" + String.join(",", fields) + "}";
  }

  @Override
  public String toString() {
    return "PublishableKeyOptions" + toJson();
  }

  /** Settings for a {@link PublishableKeyOptions}. */
  public static final class Builder {
    private Duration expiresIn;
    private List<String> allowedOrigins;
    private String deviceKey;
    private Long maxUnits;
    private String label;

    private Builder() {}

    /**
     * How long the key works, in whole seconds: from a minute to a day. The API's default is an
     * hour. Keep it short and give the app a way to fetch another.
     */
    public Builder expiresIn(Duration expiresIn) {
      this.expiresIn = expiresIn;
      return this;
    }

    /**
     * Origins the key may be used from, such as {@code https://app.example.com} or {@code
     * https://*.example.com}. Browsers enforce this; a program can send any origin, so also
     * keep the key short-lived or capped.
     */
    public Builder allowedOrigins(List<String> allowedOrigins) {
      this.allowedOrigins =
          allowedOrigins == null
              ? null
              : Collections.unmodifiableList(new ArrayList<>(allowedOrigins));
      return this;
    }

    /** As {@link #allowedOrigins(List)}. */
    public Builder allowedOrigins(String... allowedOrigins) {
      return allowedOrigins(Arrays.asList(allowedOrigins));
    }

    /**
     * Locks the key to one device: the {@link DeviceKey#thumbprint()} of the device key the app
     * made and sent you.
     */
    public Builder deviceKey(String deviceKey) {
      this.deviceKey = deviceKey;
      return this;
    }

    /** The most units the key may use in its life. */
    public Builder maxUnits(long maxUnits) {
      this.maxUnits = maxUnits;
      return this;
    }

    /** Your own name for whoever the key is for, shown beside its usage. No personal data. */
    public Builder label(String label) {
      this.label = label;
      return this;
    }

    public PublishableKeyOptions build() {
      return new PublishableKeyOptions(this);
    }
  }
}
