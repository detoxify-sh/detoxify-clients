package sh.detoxify.client;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertTrue;
import static org.junit.Assume.assumeTrue;

import android.os.Looper;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.spec.ECGenParameterSpec;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.Test;
import org.junit.runner.RunWith;

/**
 * The client on Android itself: its defaults there, a device key held in the Android Keystore,
 * and every conformance case, against the conformance server on the machine running the
 * emulator (the instrumentation argument {@code conformanceUrl}; see the README).
 */
@RunWith(AndroidJUnit4.class)
public class AndroidConformanceTest {
  private static String serverUrl() {
    String url = InstrumentationRegistry.getArguments().getString("conformanceUrl");

    assumeTrue("no conformanceUrl was given", url != null && !url.isEmpty());
    return url;
  }

  private static Map<?, ?> cases() throws Exception {
    ByteArrayOutputStream json = new ByteArrayOutputStream();
    byte[] buffer = new byte[8192];

    try (InputStream in =
        InstrumentationRegistry.getInstrumentation().getContext().getAssets().open("cases.json")) {
      for (int count; (count = in.read(buffer)) != -1; ) json.write(buffer, 0, count);
    }
    return (Map<?, ?>) Json.parse(new String(json.toByteArray(), StandardCharsets.UTF_8));
  }

  @Test
  public void knowsItIsOnAndroidAndIsAClientThere() {
    assertTrue(Detoxify.onAndroid(System::getProperty));
    assertEquals(Mode.CLIENT, Detoxify.create().getMode());
    assertEquals(Mode.CLIENT, Detoxify.builder().publishableKey("dtxp_app").build().getMode());
    try {
      Detoxify.builder().apiKey("dtx_never_in_an_app").build();
      throw new AssertionError("an API key was accepted in an app");
    } catch (DetoxifyException e) {
      assertEquals("invalid_configuration", e.getCode());
    }
    // A server that happens to run on Android can still say so.
    assertEquals(
        Mode.SERVER, Detoxify.builder().mode(Mode.SERVER).apiKey("dtx_k").build().getMode());
  }

  @Test
  public void usesTheTransportAndroidHas() {
    assertTrue(Transport.forThisRuntime() instanceof UrlConnectionTransport);
  }

  @Test
  public void playsEveryCaseBlockingAndAsync() throws Exception {
    String serverUrl = serverUrl();
    Map<?, ?> cases = cases();
    List<String> failures = new ArrayList<>();
    int played = 0;

    for (Object each : (List<?>) cases.get("cases")) {
      Map<?, ?> entry = (Map<?, ?>) each;

      for (boolean async : new boolean[] {false, true}) {
        try {
          // The runtime's own transport: here, the one being tested.
          ConformanceRunner.play(cases, serverUrl, entry, async, null);
          played++;
        } catch (Throwable problem) {
          failures.add(entry.get("name") + (async ? " (async): " : ": ") + problem);
        }
      }
    }
    assertTrue(failures.size() + " failed:\n" + String.join("\n", failures), failures.isEmpty());
    assertTrue("only " + played + " cases were played", played > 100);
  }

  @Test
  public void signsWithAKeyTheAndroidKeystoreHoldsAndWillNotExport() throws Exception {
    String serverUrl = serverUrl();
    String alias = "detoxify-device-key-test";
    KeyPairGenerator generator =
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore");

    generator.initialize(
        new KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(new ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .build());
    KeyPair pair = generator.generateKeyPair();

    try {
      assertEquals(null, pair.getPrivate().getEncoded());
      DeviceKey device = DeviceKey.of(pair);
      AtomicReference<DeviceKey> asked = new AtomicReference<>();
      String name = "client_mode_device_proof";
      Detoxify detoxify =
          Detoxify.builder()
              .baseUrl(serverUrl + "/case/" + name)
              .deviceKey(device)
              .publishableKey(
                  given -> {
                    asked.set(given);
                    return "dtxp_conformance_first_0123456789abcdef";
                  })
              .waiter(delay -> CompletableFuture.completedFuture(null))
              .build();

      ConformanceRunner.control(serverUrl, "DELETE", "/_requests/" + name);
      assertNotNull(detoxify.analyze("hello"));
      assertEquals(device, asked.get());
      List<?> requests =
          (List<?>) Json.parse(ConformanceRunner.control(serverUrl, "GET", "/_requests/" + name));

      assertTrue(requests.size() >= 1);
      for (Object each : requests) {
        Map<?, ?> proof = (Map<?, ?>) ((Map<?, ?>) each).get("deviceProof");

        assertNotNull("a request without a DPoP header", proof);
        assertEquals(String.valueOf(proof.get("problem")), Boolean.TRUE, proof.get("valid"));
        assertEquals(device.thumbprint(), proof.get("thumbprint"));
      }
    } finally {
      KeyStore store = KeyStore.getInstance("AndroidKeyStore");

      store.load(null);
      store.deleteEntry(alias);
    }
  }

  @Test
  public void aCallFromTheMainThreadsLooperIsNotTheNetworkOnIt() throws Exception {
    String serverUrl = serverUrl();
    String name = "success";
    AtomicReference<Object> outcome = new AtomicReference<>();

    ConformanceRunner.control(serverUrl, "DELETE", "/_requests/" + name);
    InstrumentationRegistry.getInstrumentation()
        .runOnMainSync(
            () -> {
              assertTrue(Looper.getMainLooper().isCurrentThread());
              // Android throws NetworkOnMainThreadException for a request made on this thread;
              // the async form must start one without making it here.
              Detoxify.builder()
                  .baseUrl(serverUrl + "/case/" + name)
                  .build()
                  .analyzeAsync("hello")
                  .whenComplete((result, error) -> outcome.set(error != null ? error : result));
            });
    for (int waited = 0; outcome.get() == null && waited < 100; waited++) Thread.sleep(100);
    assertTrue(String.valueOf(outcome.get()), outcome.get() instanceof AnalyzeResult);
  }
}
