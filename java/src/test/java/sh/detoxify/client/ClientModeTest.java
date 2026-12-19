package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.Signature;
import java.security.interfaces.ECPublicKey;
import java.security.spec.ECGenParameterSpec;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Function;
import java.util.function.Supplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** Client mode, publishable keys and device keys, against a server that records what it is sent. */
class ClientModeTest {
  private static final String OK =
      "{\"model\":\"detoxify\",\"scores\":{\"toxicity\":0.1,\"severe_toxicity\":0.1,"
          + "\"obscene\":0.1,\"threat\":0.1,\"insult\":0.1,\"identity_attack\":0.1}}";
  private static final String EXPIRED =
      "{\"error\":{\"code\":\"publishable_key_expired\",\"message\":\"Expired.\"}}";

  private HttpServer server;
  /** Each request's Authorization header, or null where it had none. */
  private final List<String> authorizations = Collections.synchronizedList(new ArrayList<>());
  /** Each request's DPoP header, or null where it had none. */
  private final List<String> proofs = Collections.synchronizedList(new ArrayList<>());
  /** Whether a request with this Authorization header is told its key has expired. */
  private volatile Function<String, Boolean> expired = authorization -> false;

  @BeforeEach
  void start() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    // Several requests are answered at once, as calls made together need.
    server.setExecutor(Executors.newCachedThreadPool());
    server.createContext(
        "/v1/analyze",
        exchange -> {
          exchange.getRequestBody().readAllBytes();
          String authorization = exchange.getRequestHeaders().getFirst("authorization");
          authorizations.add(authorization);
          proofs.add(exchange.getRequestHeaders().getFirst("dpop"));
          boolean refused = expired.apply(authorization);
          byte[] answer = (refused ? EXPIRED : OK).getBytes(StandardCharsets.UTF_8);
          exchange.sendResponseHeaders(refused ? 401 : 200, answer.length);
          try (OutputStream out = exchange.getResponseBody()) {
            out.write(answer);
          }
        });
    server.start();
  }

  @AfterEach
  void stop() {
    server.stop(0);
  }

  private String url() {
    return "http://127.0.0.1:" + server.getAddress().getPort();
  }

  private Detoxify.Builder client() {
    return Detoxify.builder()
        .mode(Mode.CLIENT)
        .baseUrl(url())
        .cache(CacheOptions.disabled())
        .environment(variable -> "dtx_from_env");
  }

  private static String configuration(Supplier<?> make) {
    try {
      make.get();
    } catch (DetoxifyException e) {
      assertNull(e.getStatus());
      return e.getCode();
    }
    return "no error";
  }

  @Test
  void isServerUnlessAskedForAndNeverReadsTheEnvironmentAsAClient() {
    assertEquals(Mode.SERVER, Detoxify.builder().apiKey(null).build().getMode());
    Detoxify detoxify = client().build();
    assertEquals(Mode.CLIENT, detoxify.getMode());
    detoxify.analyze("hi");
    client().publishableKey("dtxp_app").build().analyze("hi");
    assertEquals(Arrays.asList(null, "Bearer dtxp_app"), authorizations);
  }

  @Test
  void isAClientWithoutBeingAskedWhenGivenAPublishableKeyOrADeviceKey() {
    Detoxify.Builder[] given = {
      Detoxify.builder().publishableKey("dtxp_app"),
      Detoxify.builder().publishableKey(() -> "dtxp_app"),
      Detoxify.builder().publishableKey(device -> "dtxp_app"),
      Detoxify.builder().deviceKey(DeviceKey.generate())
    };

    for (Detoxify.Builder builder : given) {
      assertEquals(Mode.CLIENT, builder.environment(variable -> "dtx_from_env").build().getMode());
    }
  }

  @Test
  void isAClientOnAndroidWithoutBeingAskedAndAServerThereOnlyWhenTold() {
    Function<String, String> android =
        property -> "java.runtime.name".equals(property) ? "Android Runtime" : null;
    Detoxify.Builder builder =
        Detoxify.builder()
            .baseUrl(url())
            .cache(CacheOptions.disabled())
            .property(android)
            .environment(variable -> "dtx_from_env");

    assertEquals(Mode.CLIENT, builder.build().getMode());
    // The environment's key is not read: the request goes without one.
    builder.build().analyze("hi");
    assertEquals(Collections.singletonList(null), authorizations);
    assertEquals(
        "invalid_configuration",
        configuration(() -> Detoxify.builder().property(android).apiKey("dtx_k").build()));
    assertEquals(
        Mode.SERVER,
        Detoxify.builder().property(android).mode(Mode.SERVER).apiKey("dtx_k").build().getMode());
    assertFalse(Detoxify.onAndroid(System::getProperty));
  }

  @Test
  void aFunctionThatTakesTheDeviceKeyGetsOneAndEveryRequestIsSignedWithIt() {
    List<DeviceKey> asked = Collections.synchronizedList(new ArrayList<>());
    java.util.concurrent.atomic.AtomicInteger fetches = new java.util.concurrent.atomic.AtomicInteger();
    Detoxify detoxify =
        client()
            .publishableKey(
                device -> {
                  asked.add(device);
                  return "dtxp_key_" + fetches.incrementAndGet();
                })
            .build();

    expired = authorization -> "Bearer dtxp_key_1".equals(authorization);
    detoxify.analyze("hi");
    assertEquals(Arrays.asList("Bearer dtxp_key_1", "Bearer dtxp_key_2"), authorizations);
    // One device key for the client's life, whatever the publishable key.
    assertEquals(2, asked.size());
    assertSame(asked.get(0), asked.get(1));
    for (String proof : proofs) {
      Map<?, ?> header =
          (Map<?, ?>)
              Json.parse(
                  new String(
                      Base64.getUrlDecoder().decode(proof.split("\\.")[0]), StandardCharsets.UTF_8));
      Map<?, ?> jwk = (Map<?, ?>) header.get("jwk");

      assertTrue(asked.get(0).toString().contains(asked.get(0).thumbprint()));
      assertEquals(32, Base64.getUrlDecoder().decode((String) jwk.get("x")).length);
    }
    assertEquals(2, proofs.size());
    assertFalse(proofs.contains(null));
  }

  @Test
  void aFunctionThatTakesTheDeviceKeyIsGivenTheAppsOwn() {
    DeviceKey mine = DeviceKey.generate();
    List<DeviceKey> asked = new ArrayList<>();
    Detoxify detoxify =
        client()
            .deviceKey(mine)
            .publishableKey(
                device -> {
                  asked.add(device);
                  return "dtxp_app";
                })
            .build();

    detoxify.analyze("hi");
    assertEquals(Collections.singletonList(mine), asked);
    assertEquals(1, proofs.size());
    assertFalse(proofs.contains(null));
  }

  @Test
  void refusesAModeItDoesNotKnow() {
    assertEquals("invalid_configuration", configuration(() -> Detoxify.builder().mode(null).build()));
  }

  @Test
  void refusesAnApiKeyFromTheEnvironmentThatIsAPublishableKey() {
    assertEquals(
        "invalid_configuration",
        configuration(() -> Detoxify.builder().environment(variable -> "dtxp_misplaced").build()));
  }

  @Test
  void refusesAPublishableKeyOrAWayToFetchOneInServerMode() {
    assertEquals(
        "invalid_configuration",
        configuration(
            () -> Detoxify.builder().mode(Mode.SERVER).apiKey(null).publishableKey("dtxp_k").build()));
    assertEquals(
        "invalid_configuration",
        configuration(
            () ->
                Detoxify.builder()
                    .mode(Mode.SERVER)
                    .apiKey(null)
                    .publishableKey(() -> "dtxp_k")
                    .build()));
  }

  @Test
  void neverPutsARefusedKeyInTheError() {
    List<Supplier<Detoxify>> setups =
        Arrays.asList(
            () -> Detoxify.builder().mode(Mode.CLIENT).apiKey("dtx_secret_value").build(),
            () -> Detoxify.builder().mode(Mode.CLIENT).publishableKey("dtx_secret_value").build(),
            () -> Detoxify.builder().apiKey("dtxp_secret_value").build());

    for (Supplier<Detoxify> setup : setups) {
      DetoxifyException error = assertThrows(DetoxifyException.class, setup::get);
      assertEquals("invalid_configuration", error.getCode());
      assertFalse(error.toString().contains("secret_value"));
    }
  }

  @Test
  void cannotMintAsAClientOrWithoutAnApiKey() {
    Detoxify asClient = client().publishableKey("dtxp_app").build();
    Detoxify keyless = Detoxify.builder().apiKey(null).baseUrl(url()).build();

    assertEquals("invalid_configuration", configuration(asClient::createPublishableKey));
    assertEquals("invalid_configuration", configuration(keyless::createPublishableKey));
    CompletionException failed =
        assertThrows(
            CompletionException.class,
            () -> asClient.createPublishableKeyAsync(PublishableKeyOptions.defaults()).join());
    assertEquals("invalid_configuration", ((DetoxifyException) failed.getCause()).getCode());
    assertEquals(Collections.emptyList(), authorizations);
  }

  @Test
  void fetchesAKeyOnceForCallsMadeTogetherAndKeepsItForLaterOnes() {
    AtomicInteger fetches = new AtomicInteger();
    Detoxify detoxify =
        client()
            .publishableKey(
                () -> {
                  int fetch = fetches.incrementAndGet();
                  try {
                    Thread.sleep(50);
                  } catch (InterruptedException e) {
                    throw new IllegalStateException(e);
                  }
                  return "dtxp_" + fetch;
                })
            .build();

    CompletableFuture.allOf(
            detoxify.analyzeAsync("a"), detoxify.analyzeAsync("b"), detoxify.analyzeAsync("c"))
        .join();
    detoxify.analyze("d");

    assertEquals(1, fetches.get());
    assertEquals(Collections.nCopies(4, "Bearer dtxp_1"), authorizations);
  }

  @Test
  void replacesAnExpiredKeyOnceForCallsThatFindItExpiredTogether() {
    AtomicInteger fetches = new AtomicInteger();
    expired = "Bearer dtxp_1"::equals;
    Detoxify detoxify = client().publishableKey(() -> "dtxp_" + fetches.incrementAndGet()).build();

    CompletableFuture.allOf(
            detoxify.analyzeAsync("a"), detoxify.analyzeAsync("b"), detoxify.analyzeAsync("c"))
        .join();

    assertEquals(2, fetches.get());
  }

  @Test
  void refusesAnApiKeyItsKeyFunctionReturnsWithoutSendingIt() {
    Detoxify detoxify = client().publishableKey(() -> "dtx_leaked_from_the_server").build();
    DetoxifyException error = assertThrows(DetoxifyException.class, () -> detoxify.analyze("hi"));

    assertEquals("invalid_configuration", error.getCode());
    assertFalse(error.toString().contains("leaked"));
    assertEquals(Collections.emptyList(), authorizations);
  }

  @Test
  void passesOnWhatItsKeyFunctionThrowsAndAsksAgainNextTime() {
    AtomicBoolean fail = new AtomicBoolean(true);
    IllegalStateException refusal = new IllegalStateException("your server said no");
    Detoxify detoxify =
        client()
            .publishableKey(
                () -> {
                  if (fail.get()) throw refusal;
                  return "dtxp_ok";
                })
            .build();

    assertSame(refusal, assertThrows(IllegalStateException.class, () -> detoxify.analyze("hi")));
    assertSame(
        refusal,
        assertThrows(CompletionException.class, () -> detoxify.analyzeAsync("hi").join()).getCause());
    fail.set(false);
    assertNotNull(detoxify.analyze("hi"));
  }

  @Test
  void raisesAnExpiredFixedKeyAsAnAuthenticationException() {
    expired = authorization -> true;
    Detoxify detoxify = client().publishableKey("dtxp_fixed").build();
    AuthenticationException error =
        assertThrows(AuthenticationException.class, () -> detoxify.analyze("hi"));

    assertEquals("publishable_key_expired", error.getCode());
    assertEquals(1, authorizations.size());
  }

  @Test
  void aMintedKeyDoesNotPrintItsKey() {
    PublishableKey key =
        new PublishableKey("pk_1", "dtxp_secret_value", "2030-01-01T00:00:00.000Z", null, null, null, null);

    assertFalse(key.toString().contains("secret_value"));
    assertEquals(
        "{\"expires_in\":600,\"allowed_origins\":[\"https://app.example.com\"],\"max_units\":200}",
        PublishableKeyOptions.builder()
            .expiresIn(java.time.Duration.ofMinutes(10))
            .allowedOrigins("https://app.example.com")
            .maxUnits(200)
            .build()
            .toJson());
    assertEquals("{}", PublishableKeyOptions.defaults().toJson());
  }

  private static KeyPair pairOn(String curve) throws Exception {
    KeyPairGenerator generator = KeyPairGenerator.getInstance("EC");
    generator.initialize(new ECGenParameterSpec(curve));
    return generator.generateKeyPair();
  }

  @Test
  void aDeviceKeyHasAThumbprintThatSurvivesBeingKept() throws Exception {
    KeyPair pair = pairOn("secp256r1");
    DeviceKey device = DeviceKey.of(pair);

    assertTrue(device.thumbprint().matches("^[A-Za-z0-9_-]{43}$"), device.thumbprint());
    assertEquals(device.thumbprint(), DeviceKey.of(pair).thumbprint());
    assertEquals(
        device.thumbprint(),
        DeviceKey.of(pair.getPrivate(), (ECPublicKey) pair.getPublic()).thumbprint());
    assertFalse(DeviceKey.generate().thumbprint().equals(device.thumbprint()));
  }

  @Test
  void aDeviceKeyIsRefusedIfItIsNotAP256Key() throws Exception {
    KeyPair other = pairOn("secp384r1");
    KeyPairGenerator rsa = KeyPairGenerator.getInstance("RSA");
    rsa.initialize(2048);

    assertTrue(
        assertThrows(IllegalArgumentException.class, () -> DeviceKey.of(other))
            .getMessage()
            .contains("P-256"));
    assertThrows(IllegalArgumentException.class, () -> DeviceKey.of(rsa.generateKeyPair()));
  }

  @Test
  void aDeviceKeyIsForClientModeOnlyAndSignsNothingWithoutAPublishableKey() {
    DeviceKey device = DeviceKey.generate();

    assertEquals(
        "invalid_configuration",
        configuration(
            () -> Detoxify.builder().mode(Mode.SERVER).apiKey(null).deviceKey(device).build()));
    client().deviceKey(device).build().analyze("hi");
    assertEquals(Collections.singletonList(null), proofs);
  }

  @Test
  void aDeviceKeySignsEachRequestWithAProofItsPublicKeyVerifies() throws Exception {
    KeyPair pair = pairOn("secp256r1");
    DeviceKey device = DeviceKey.of(pair);
    Detoxify detoxify = client().publishableKey("dtxp_app").deviceKey(device).build();
    Base64.Decoder base64url = Base64.getUrlDecoder();

    // Many proofs: a signature's r or s is shorter than 32 bytes, or has its top bit set, only
    // some of the time, and each must still come out as 64 bytes that verify.
    for (int i = 0; i < 40; i++) detoxify.analyze("text " + i);
    assertEquals(40, proofs.size());
    assertEquals(40, new java.util.HashSet<>(proofs).size());
    for (String proof : proofs) {
      String[] parts = proof.split("\\.");
      assertEquals(3, parts.length);
      Map<?, ?> header =
          (Map<?, ?>) Json.parse(new String(base64url.decode(parts[0]), StandardCharsets.UTF_8));
      Map<?, ?> payload =
          (Map<?, ?>) Json.parse(new String(base64url.decode(parts[1]), StandardCharsets.UTF_8));
      Map<?, ?> jwk = (Map<?, ?>) header.get("jwk");
      byte[] signature = base64url.decode(parts[2]);

      assertEquals("dpop+jwt", header.get("typ"));
      assertEquals("ES256", header.get("alg"));
      assertEquals(new java.util.HashSet<>(Arrays.asList("kty", "crv", "x", "y")), jwk.keySet());
      assertEquals(32, base64url.decode((String) jwk.get("x")).length);
      assertEquals(32, base64url.decode((String) jwk.get("y")).length);
      assertEquals("POST", payload.get("htm"));
      assertEquals(url() + "/v1/analyze", payload.get("htu"));
      assertEquals(64, signature.length);
      Signature verifier = Signature.getInstance("SHA256withECDSAinP1363Format");
      verifier.initVerify(pair.getPublic());
      verifier.update((parts[0] + "." + parts[1]).getBytes(StandardCharsets.US_ASCII));
      assertTrue(verifier.verify(signature));
    }
  }

  @Test
  void aDerSignatureBecomesRThenSWhateverItsNumbersLengths() {
    // r with a leading zero byte (its top bit is set), s one byte short of 32.
    byte[] der = new byte[2 + 2 + 33 + 2 + 31];
    der[0] = 0x30;
    der[1] = (byte) (der.length - 2);
    der[2] = 0x02;
    der[3] = 33;
    der[5] = (byte) 0x80;
    der[37] = 0x02;
    der[38] = 31;
    der[39] = 0x7f;
    byte[] out = DeviceKey.rThenS(der);

    assertEquals(64, out.length);
    assertEquals((byte) 0x80, out[0]);
    assertEquals(0, out[32]);
    assertEquals(0x7f, out[33]);
    assertThrows(IllegalArgumentException.class, () -> DeviceKey.rThenS(new byte[] {0x30, 0x02, 0x02}));
  }
}
