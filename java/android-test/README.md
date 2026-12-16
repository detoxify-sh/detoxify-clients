# The Java client on Android

The Java client is one jar for every platform. This project proves that jar works on Android: it
installs a test on an emulator or a device, and the test plays every conformance case there,
through the transport Android uses, and signs requests with a key held in the Android Keystore.

It is run by hand, and is not part of the client's own tests. It needs the Android SDK
(`ANDROID_HOME`), Gradle 8.13 or later, Node.js, and an emulator or device that `adb devices`
lists.

```sh
# 1. The jar under test.
(cd .. && mvn package -DskipTests)

# 2. The conformance server, on this machine.
PORT=38917 node ../../conformance/server.mjs &

# 3. The tests. An emulator reaches this machine at 10.0.2.2; for a device on USB, run
#    `adb reverse tcp:38917 tcp:38917` and use http://127.0.0.1:38917.
gradle connectedDebugAndroidTest \
  -Pandroid.testInstrumentationRunnerArguments.conformanceUrl=http://10.0.2.2:38917
```

Without `conformanceUrl` the tests that need the server are skipped. The report is in
`build/reports/androidTests/connected/`.
