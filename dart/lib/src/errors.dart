/// One problem with one field of a request, on `invalid_request`.
final class ErrorDetail {
  const ErrorDetail({required this.path, required this.message});

  /// The field, such as `text`.
  final String path;
  final String message;

  @override
  bool operator ==(Object other) =>
      other is ErrorDetail && other.path == path && other.message == message;

  @override
  int get hashCode => Object.hash(path, message);

  @override
  String toString() => '$path: $message';
}

/// Anything the API refused, or that went wrong reaching it. Catch this to catch everything the
/// client throws; catch a subclass for one kind of problem.
///
/// [code] is the API's stable error code (a string, so a code newer than this client still
/// arrives); `unexpected_response` when the answer was not the API's; `invalid_configuration`
/// when the client was set up in a way it refuses (an API key in client mode, say), which is
/// found before anything is sent; `invalid_webhook` when `verifyWebhook` finds a delivery is
/// not genuine; `wait_timeout` when `waitForResult` ran out of time; null for a network
/// problem. [message] is for people and may
/// change: branch on [code] or the class, not on it.
class DetoxifyException implements Exception {
  DetoxifyException(
    this.message, {
    required this.code,
    required this.status,
    this.details,
    this.helpUrl,
    this.retryAfter,
    this.cause,
  });

  final String message;
  final String? code;

  /// The HTTP status, or null if no response arrived.
  final int? status;

  /// Per-field problems, on `invalid_request`.
  final List<ErrorDetail>? details;

  /// Where a person can resolve it: subscribe, pay, or sign up. On quota and suspension.
  final String? helpUrl;

  /// How long the API asked us to wait before trying again, if it said.
  final Duration? retryAfter;

  /// What failed underneath, for a [NetworkException]: a `SocketException`, say.
  final Object? cause;

  // The class, code and message only. The request (and so the key) is never part of an
  // exception, and the cause is left out because its text is not ours to vouch for.
  @override
  String toString() =>
      '$runtimeType${code == null ? '' : ' ($code${status == null ? '' : ', HTTP $status'})'}: '
      '$message';
}

/// The request was not valid (`invalid_request`), or the text too long (`payload_too_large`).
class InvalidRequestException extends DetoxifyException {
  InvalidRequestException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// The key was not accepted (`unauthorized`), or a publishable key has expired
/// (`publishable_key_expired`): fetch a new one from your server.
class AuthenticationException extends DetoxifyException {
  AuthenticationException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// The key is genuine and may not be used this way (`key_not_allowed`): a publishable key from
/// an origin or device it is not locked to, or used for anything but analyzing. Or the
/// account's plan does not have what was asked for: a model (`model_not_allowed`), or an
/// asynchronous call (`plan_required`). [helpUrl] says where to get it.
class PermissionDeniedException extends DetoxifyException {
  PermissionDeniedException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// The allowance is used up: the free plan's month (`quota_exceeded`), the day's calls without
/// a key (`anonymous_quota_exceeded`), or the units a publishable key was given
/// (`publishable_key_exhausted`). [helpUrl] says where to get more, when there is somewhere.
class QuotaExceededException extends DetoxifyException {
  QuotaExceededException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// The account is suspended until its unpaid usage is paid (`account_suspended`).
class AccountSuspendedException extends DetoxifyException {
  AccountSuspendedException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// Too many requests in a short time (`rate_limited`). Retried automatically first.
class RateLimitException extends DetoxifyException {
  RateLimitException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// The service could not answer right now. Retried automatically first, except
/// `internal_error`.
class ServiceUnavailableException extends DetoxifyException {
  ServiceUnavailableException(super.message,
      {required super.code,
      required super.status,
      super.details,
      super.helpUrl,
      super.retryAfter});
}

/// The API could not be reached, or did not answer in time. Retried automatically first.
class NetworkException extends DetoxifyException {
  NetworkException(super.message, {super.cause})
      : super(code: null, status: null);
}

typedef _Make = DetoxifyException Function(String message,
    {required String? code,
    required int? status,
    List<ErrorDetail>? details,
    String? helpUrl,
    Duration? retryAfter});

const Map<String, _Make> _classes = {
  'invalid_request': InvalidRequestException.new,
  'payload_too_large': InvalidRequestException.new,
  'unauthorized': AuthenticationException.new,
  'publishable_key_expired': AuthenticationException.new,
  'key_not_allowed': PermissionDeniedException.new,
  'model_not_allowed': PermissionDeniedException.new,
  'plan_required': PermissionDeniedException.new,
  'publishable_key_exhausted': QuotaExceededException.new,
  'quota_exceeded': QuotaExceededException.new,
  'anonymous_quota_exceeded': QuotaExceededException.new,
  'account_suspended': AccountSuspendedException.new,
  'rate_limited': RateLimitException.new,
  'internal_error': ServiceUnavailableException.new,
  'analysis_failed': ServiceUnavailableException.new,
  'overloaded': ServiceUnavailableException.new,
  'auth_unavailable': ServiceUnavailableException.new,
  'metering_unavailable': ServiceUnavailableException.new,
  'analysis_timeout': ServiceUnavailableException.new,
};

/// The exception for an API error code, as the right class.
DetoxifyException exceptionFor(
  String message, {
  required String code,
  required int status,
  List<ErrorDetail>? details,
  String? helpUrl,
  Duration? retryAfter,
}) =>
    (_classes[code] ?? DetoxifyException.new)(message,
        code: code,
        status: status,
        details: details,
        helpUrl: helpUrl,
        retryAfter: retryAfter);

/// A mistake in how the client was set up, found before anything is sent.
DetoxifyException configurationException(String message) =>
    DetoxifyException(message, code: 'invalid_configuration', status: null);

/// A request to a webhook that is not a genuine delivery, and which check said so. The
/// message never holds the secret or the signature that was expected.
DetoxifyException invalidWebhookException(String problem) => DetoxifyException(
      'This is not a genuine webhook delivery: $problem.',
      code: 'invalid_webhook',
      status: null,
    );

/// `waitForResult` out of time, having [waited] this long between its asks.
DetoxifyException waitTimeoutException(Duration waited) {
  final seconds = waited.inMicroseconds / Duration.microsecondsPerSecond;
  // 1, not 1.0: a whole number of seconds reads as one.
  final shown = seconds == seconds.truncateToDouble()
      ? seconds.toStringAsFixed(0)
      : '$seconds';
  return DetoxifyException(
    'The result was still pending after $shown seconds of waiting.',
    code: 'wait_timeout',
    status: null,
  );
}
