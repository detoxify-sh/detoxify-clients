import 'dart:convert';

import 'errors.dart';
import 'result.dart';
import 'sha256.dart';
import 'store.dart' show defaultModel;

// What an asynchronous call needs that is not a request: the id a text's result has, and
// checking that a webhook delivery is genuine. Neither needs a client, a key or a mode, so
// both are plain functions. Nothing here uses `dart:io`, so they work wherever Dart does.

/// What a delivery says happened: a result is ready, or the call could not be scored.
final class WebhookEvent {
  const WebhookEvent({
    required this.id,
    required this.type,
    required this.created,
    required this.environment,
    required this.resultId,
    this.result,
    this.error,
  });

  /// This delivery's id, the same on every retry: drop one you have already handled.
  final String id;

  /// `analysis.completed` or `analysis.failed`; or a type newer than this client, as sent.
  final String type;

  /// When the result was ready, ISO 8601, as the API wrote it (`DateTime.parse` reads it).
  final String created;

  /// The environment the call named.
  final String environment;

  /// The id the call was answered with ([Submission.id]).
  final String resultId;

  /// The scores, on `analysis.completed`: what `analyze` would have answered. Null otherwise.
  final AnalyzeResult? result;

  /// Why, on `analysis.failed`. Null otherwise.
  final ResultError? error;

  /// The event as the API sent it, `result_id` under the API's own name; `result` and
  /// `error` only when there is one.
  Map<String, Object> toJson() => {
        'id': id,
        'type': type,
        'created': created,
        'environment': environment,
        'result_id': resultId,
        if (result != null) 'result': result!.toJson(),
        if (error != null) 'error': error!.toJson(),
      };

  @override
  bool operator ==(Object other) =>
      other is WebhookEvent &&
      other.id == id &&
      other.type == type &&
      other.created == created &&
      other.environment == environment &&
      other.resultId == resultId &&
      other.result == result &&
      other.error == error;

  @override
  int get hashCode =>
      Object.hash(id, type, created, environment, resultId, result, error);

  @override
  String toString() => 'WebhookEvent(${toJson()})';
}

/// How far a delivery's timestamp may be from now unless told otherwise.
const defaultWebhookTolerance = Duration(seconds: 300);

/// The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
/// here and not left to `trim()` or `\s`, whose sets differ, so that it is the same list
/// every client carries.
const _whitespace = <int>{
  0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, //
  0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028,
  0x2029, 0x202f, 0x205f, 0x3000, 0xfeff,
};

/// A text as the API cleans it before it measures, scores or names it: no whitespace at
/// either end, and each run of whitespace inside as one space.
String _cleaned(String text) {
  final out = StringBuffer();
  var pending = false;

  for (final rune in text.runes) {
    if (_whitespace.contains(rune)) {
      pending = out.isNotEmpty;
    } else {
      if (pending) out.writeCharCode(0x20);
      out.writeCharCode(rune);
      pending = false;
    }
  }
  return out.toString();
}

String _hex(List<int> bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

/// The id the result of scoring [text] with [model] has: what `submit` answers with for
/// them, computed here without a request. With it you can tell which text a webhook's
/// delivery is about without keeping the ids you were given.
///
/// It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API
/// cleans it. No model named is the default model (`detoxify`).
String resultId(String text, {String? model}) => _hex(
      sha256(utf8.encode('${model ?? defaultModel}\u0000${_cleaned(text)}')),
    );

/// The value of the header called [name] (in lower case), whatever case it was sent in.
String? _header(Map<String, String> headers, String name) {
  for (final MapEntry(:key, :value) in headers.entries) {
    if (key.toLowerCase() == name) return value;
  }
  return null;
}

bool _isDigits(String value) =>
    value.isNotEmpty &&
    value.codeUnits.every((unit) => unit >= 0x30 && unit <= 0x39);

/// Checks that a request to your webhook came from us, and returns what it says.
///
/// [secret] is the webhook's secret (`whsec_...`), as the console showed it. [headers] are
/// the request's, by name in any case (Shelf's `request.headers`, say). [body] is the
/// request's body exactly as it arrived, before any JSON parsing, as a `String` or as its
/// bytes (a `List<int>`, such as a `Uint8List`): a body parsed and written out again is not
/// the body that was signed.
///
/// [tolerance] is how far the delivery's timestamp may be from now, 300 seconds unless you
/// say. [now] is the present time, for tests; the default is the clock.
///
/// Throws a [DetoxifyException] of code `invalid_webhook` if the signature is not ours, the
/// delivery is older than the tolerance (someone sending an old one again), or the body is
/// not an event. Answer those with a 400, and anything this returns with a 2xx.
WebhookEvent verifyWebhook(
  String secret,
  Map<String, String> headers,
  Object body, {
  Duration tolerance = defaultWebhookTolerance,
  DateTime? now,
}) {
  if (secret.isEmpty) {
    throw configurationException(
      "verifyWebhook() needs the webhook's secret (whsec_...).",
    );
  }
  final List<int> bytes = switch (body) {
    final String text => utf8.encode(text),
    final List<int> raw => raw,
    _ => throw ArgumentError.value(
        body.runtimeType,
        'body',
        'must be a String or the bytes, a List<int>',
      ),
  };

  final id = _header(headers, 'webhook-id');
  final timestamp = _header(headers, 'webhook-timestamp');
  final signature = _header(headers, 'webhook-signature');
  if (id == null || timestamp == null || signature == null) {
    throw invalidWebhookException(
      'a webhook-id, webhook-timestamp or webhook-signature header is missing',
    );
  }
  if (!_isDigits(timestamp)) {
    throw invalidWebhookException('its timestamp is not a whole number');
  }

  // Too many digits to be an int is further from now than any tolerance.
  final sentAt = int.tryParse(timestamp);
  final present =
      ((now ?? DateTime.now()).millisecondsSinceEpoch / 1000).floor();
  if (sentAt == null || (present - sentAt).abs() > tolerance.inSeconds) {
    throw invalidWebhookException('its timestamp is too far from now');
  }

  final expected = 'v1=${_hex(hmacSha256(utf8.encode(secret), [
        ...utf8.encode('$id.$timestamp.'),
        ...bytes
      ]))}';
  var genuine = false;
  var versioned = false;

  // Every entry is compared, and each in full whatever differs, so the time taken says
  // nothing of which entry matched or where one differed.
  for (final entry in signature.split(' ')) {
    if (!entry.startsWith('v1=')) continue;
    versioned = true;
    var difference = entry.length ^ expected.length;
    for (var i = 0; i < expected.length; i++) {
      difference |=
          expected.codeUnitAt(i) ^ (i < entry.length ? entry.codeUnitAt(i) : 0);
    }
    if (difference == 0) genuine = true;
  }
  if (!versioned) {
    throw invalidWebhookException('its signature header has no v1 signature');
  }
  if (!genuine) throw invalidWebhookException('its signature does not match');

  final event = _readEvent(bytes);
  if (event == null) throw invalidWebhookException('its body is not an event');
  return event;
}

WebhookEvent? _readEvent(List<int> body) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body, allowMalformed: true));
  } on FormatException {
    return null;
  }
  if (json is! Map<String, Object?>) return null;
  final id = json['id'];
  final type = json['type'];
  final created = json['created'];
  final environment = json['environment'];
  final resultId = json['result_id'];
  if (id is! String ||
      type is! String ||
      created is! String ||
      environment is! String ||
      resultId is! String) {
    return null;
  }

  return WebhookEvent(
    id: id,
    type: type,
    created: created,
    environment: environment,
    resultId: resultId,
    result: readResult(json['result']),
    error: readResultError(json['error']),
  );
}
