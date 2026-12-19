/// The client for the Detoxify API: toxicity scores for any text, from one call.
///
/// ```dart
/// import 'package:detoxify_sh/detoxify_sh.dart';
///
/// final detoxify = Detoxify(); // reads DETOXIFY_API_KEY
/// final result = await detoxify.analyze('You are a wonderful person');
/// ```
///
/// In an app, never your API key: a publishable key your server minted. That is client mode,
/// which a Flutter app is in without asking ([DetoxifyMode.platformDefault]).
///
/// ```dart
/// final detoxify = Detoxify(publishableKeyProvider: fetchKeyFromYourServer);
/// ```
library;

export 'src/client.dart'
    show
        Detoxify,
        DetoxifyMode,
        PublishableKeyProvider,
        defaultBaseUrl,
        defaultWaitTimeout;
export 'src/device.dart' show DeviceKey, DeviceSigner;
export 'src/errors.dart'
    hide
        configurationException,
        exceptionFor,
        invalidWebhookException,
        waitTimeoutException;
export 'src/result.dart'
    show
        AnalyzeResult,
        AsyncResult,
        CompletedResult,
        FailedResult,
        PendingResult,
        PublishableKey,
        ResultError,
        Scores,
        Submission;
export 'src/segments.dart' show maxTextLength, maxTextLengths;
export 'src/store.dart'
    show
        CacheErrorHandler,
        CacheOperation,
        CacheOptions,
        CacheStore,
        DetoxifyCache,
        defaultCacheMaxAge,
        defaultCacheMaxSize,
        defaultCacheTimeout;
export 'src/version.dart';
export 'src/webhooks.dart'
    show WebhookEvent, defaultWebhookTolerance, resultId, verifyWebhook;
