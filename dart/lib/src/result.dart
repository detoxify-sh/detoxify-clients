/// Probabilities from 0 to 1 that the text is each of these. [toxicity] is always there. Each
/// of the others is there when the answer had it and null when it had not: today the default
/// model (`original`) answers with the first six, `unbiased` with all seven, and another may
/// answer with [toxicity] alone.
final class Scores {
  const Scores({
    required this.toxicity,
    this.severeToxicity,
    this.obscene,
    this.threat,
    this.insult,
    this.identityAttack,
    this.sexualExplicit,
  });

  final double toxicity;
  final double? severeToxicity;
  final double? obscene;
  final double? threat;
  final double? insult;
  final double? identityAttack;
  final double? sexualExplicit;

  /// The scores there are, under the API's own names (`severe_toxicity`, `identity_attack`,
  /// ...) and in its order. A score the model does not return has no entry.
  Map<String, double> toJson() => {
        'toxicity': toxicity,
        if (severeToxicity != null) 'severe_toxicity': severeToxicity!,
        if (obscene != null) 'obscene': obscene!,
        if (threat != null) 'threat': threat!,
        if (insult != null) 'insult': insult!,
        if (identityAttack != null) 'identity_attack': identityAttack!,
        if (sexualExplicit != null) 'sexual_explicit': sexualExplicit!,
      };

  @override
  bool operator ==(Object other) =>
      other is Scores &&
      other.toxicity == toxicity &&
      other.severeToxicity == severeToxicity &&
      other.obscene == obscene &&
      other.threat == threat &&
      other.insult == insult &&
      other.identityAttack == identityAttack &&
      other.sexualExplicit == sexualExplicit;

  @override
  int get hashCode => Object.hash(toxicity, severeToxicity, obscene, threat,
      insult, identityAttack, sexualExplicit);

  @override
  String toString() => 'Scores(${toJson()})';
}

/// What `analyze` returns, and `analyzeSegments` a list of. Immutable, so the cache can hand out the same instance to every
/// caller without one caller's change reaching another.
final class AnalyzeResult {
  const AnalyzeResult({required this.model, required this.scores});

  /// The model that produced the scores.
  final String model;
  final Scores scores;

  /// The result as the API sent it: `{"model": ..., "scores": {...}}`.
  Map<String, Object> toJson() => {'model': model, 'scores': scores.toJson()};

  @override
  bool operator ==(Object other) =>
      other is AnalyzeResult && other.model == model && other.scores == scores;

  @override
  int get hashCode => Object.hash(model, scores);

  @override
  String toString() =>
      'AnalyzeResult(model: $model, scores: ${scores.toJson()})';
}

/// The result in a decoded JSON body, or null if the body is not one. `toxicity` must be a
/// number, whatever the model; each of the other scores is read when it is one. Fields this
/// client does not know are ignored.
AnalyzeResult? readResult(Object? json) {
  if (json is! Map<String, Object?>) return null;
  final model = json['model'];
  final scores = json['scores'];
  if (model is! String || scores is! Map<String, Object?>) return null;

  // JSON has one number type, so a score of exactly 0 or 1 may arrive as an int.
  double? score(String name) =>
      switch (scores[name]) { final num value => value.toDouble(), _ => null };
  final toxicity = score('toxicity');
  if (toxicity == null) return null;

  return AnalyzeResult(
    model: model,
    scores: Scores(
      toxicity: toxicity,
      severeToxicity: score('severe_toxicity'),
      obscene: score('obscene'),
      threat: score('threat'),
      insult: score('insult'),
      identityAttack: score('identity_attack'),
      sexualExplicit: score('sexual_explicit'),
    ),
  );
}

/// A publishable key, as `createPublishableKey` returns it.
final class PublishableKey {
  const PublishableKey({
    required this.id,
    required this.key,
    required this.expiresAt,
    this.allowedOrigins,
    this.deviceKey,
    this.maxUnits,
    this.label,
  });

  /// The key's id, which its usage is listed under. Not a credential.
  final String id;

  /// The key itself (`dtxp_...`): what you send to the app.
  final String key;

  /// When it stops working, ISO 8601, as the API wrote it (`DateTime.parse` reads it).
  final String expiresAt;

  /// The origins it may be used from, or null if it is not locked to any.
  final List<String>? allowedOrigins;

  /// The thumbprint of the device key it is locked to, or null.
  final String? deviceKey;

  /// The most units it may use in its life, or null for no cap of its own.
  final int? maxUnits;

  /// Your own name for whoever it is for, or null.
  final String? label;

  // The id only: the key is a credential, and string forms end up in logs.
  @override
  String toString() => 'PublishableKey($id, expires $expiresAt)';
}

/// The publishable key in a decoded JSON body, or null if the body is not one.
PublishableKey? readPublishableKey(Object? json) {
  if (json is! Map<String, Object?>) return null;
  final id = json['id'];
  final key = json['publishable_key'];
  final expiresAt = json['expires_at'];
  if (id is! String || key is! String || expiresAt is! String) return null;
  final allowedOrigins = json['allowed_origins'];
  final deviceKey = json['device_key'];
  final maxUnits = json['max_units'];
  final label = json['label'];

  return PublishableKey(
    id: id,
    key: key,
    expiresAt: expiresAt,
    allowedOrigins: allowedOrigins is List<Object?>
        ? List.unmodifiable(allowedOrigins.whereType<String>())
        : null,
    deviceKey: deviceKey is String ? deviceKey : null,
    maxUnits: maxUnits is num ? maxUnits.toInt() : null,
    label: label is String ? label : null,
  );
}

/// What `submit` answers with: where the result will be.
final class Submission {
  const Submission({
    required this.id,
    required this.status,
    required this.environment,
  });

  /// The result's id: what `getResult` takes, and what a webhook's delivery names.
  final String id;

  /// Always `pending`: the text has been taken, not scored.
  final String status;
  final String environment;

  /// The submission as the API sent it: `{"id": ..., "status": ..., "environment": ...}`.
  Map<String, Object> toJson() => {
        'id': id,
        'status': status,
        'environment': environment,
      };

  @override
  bool operator ==(Object other) =>
      other is Submission &&
      other.id == id &&
      other.status == status &&
      other.environment == environment;

  @override
  int get hashCode => Object.hash(id, status, environment);

  @override
  String toString() => 'Submission($id, $status, $environment)';
}

/// The submission in a decoded JSON body, or null if the body is not one.
Submission? readSubmission(Object? json) {
  if (json is! Map<String, Object?>) return null;
  final id = json['id'];
  final status = json['status'];
  final environment = json['environment'];
  if (id is! String || status is! String || environment is! String) {
    return null;
  }
  return Submission(id: id, status: status, environment: environment);
}

/// Why a call could not be scored: one of the API's error codes, and its meaning.
final class ResultError {
  const ResultError({required this.code, required this.message});

  final String code;
  final String message;

  /// `{"code": ..., "message": ...}`, as the API sent it.
  Map<String, Object> toJson() => {'code': code, 'message': message};

  @override
  bool operator ==(Object other) =>
      other is ResultError && other.code == code && other.message == message;

  @override
  int get hashCode => Object.hash(code, message);

  @override
  String toString() => '$code: $message';
}

/// The error in a decoded JSON value, or null if it is not one with a code and a message.
ResultError? readResultError(Object? json) {
  if (json is! Map<String, Object?>) return null;
  final code = json['code'];
  final message = json['message'];
  return code is String && message is String
      ? ResultError(code: code, message: message)
      : null;
}

/// The result of an asynchronous call, as `getResult` finds it: not scored yet
/// ([PendingResult]), scored ([CompletedResult]), or failed ([FailedResult]). Tell them
/// apart with a `switch`, or by [status].
sealed class AsyncResult {
  const AsyncResult({required this.id});

  /// The result's id: the one `submit` answered with.
  final String id;

  /// `pending`, `completed` or `failed`.
  String get status;

  /// The result as the API sent it: `{"id": ..., "status": ...}`, with `result` when
  /// completed and `error` when failed.
  Map<String, Object> toJson() => {'id': id, 'status': status};

  @override
  String toString() => 'AsyncResult(${toJson()})';
}

/// Not scored yet.
final class PendingResult extends AsyncResult {
  const PendingResult({required super.id});

  @override
  String get status => 'pending';

  @override
  bool operator ==(Object other) => other is PendingResult && other.id == id;

  @override
  int get hashCode => Object.hash(status, id);
}

/// Scored.
final class CompletedResult extends AsyncResult {
  const CompletedResult({required super.id, required this.result});

  /// What `analyze` would have answered.
  final AnalyzeResult result;

  @override
  String get status => 'completed';

  @override
  Map<String, Object> toJson() => {
        ...super.toJson(),
        'result': result.toJson(),
      };

  @override
  bool operator ==(Object other) =>
      other is CompletedResult && other.id == id && other.result == result;

  @override
  int get hashCode => Object.hash(status, id, result);
}

/// The call could not be scored. Returned by `getResult` and `waitForResult`, not thrown.
final class FailedResult extends AsyncResult {
  const FailedResult({
    required super.id,
    required this.code,
    required this.message,
  });

  /// Why: one of the API's error codes, such as `analysis_timeout`.
  final String code;

  /// The code's meaning, for people.
  final String message;

  @override
  String get status => 'failed';

  @override
  Map<String, Object> toJson() => {
        ...super.toJson(),
        'error': {'code': code, 'message': message},
      };

  @override
  bool operator ==(Object other) =>
      other is FailedResult &&
      other.id == id &&
      other.code == code &&
      other.message == message;

  @override
  int get hashCode => Object.hash(status, id, code, message);
}

/// The result of an asynchronous call in a decoded JSON body, or null if the body is not
/// one: a completed one must carry a result that [readResult] takes, a failed one an error
/// with a code and a message, and any other status is not one.
AsyncResult? readAsyncResult(Object? json) {
  if (json is! Map<String, Object?>) return null;
  final id = json['id'];
  if (id is! String) return null;

  switch (json['status']) {
    case 'pending':
      return PendingResult(id: id);
    case 'completed':
      final result = readResult(json['result']);
      return result == null ? null : CompletedResult(id: id, result: result);
    case 'failed':
      final error = readResultError(json['error']);
      return error == null
          ? null
          : FailedResult(id: id, code: error.code, message: error.message);
    default:
      return null;
  }
}
