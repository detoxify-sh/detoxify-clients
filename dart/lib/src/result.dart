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
