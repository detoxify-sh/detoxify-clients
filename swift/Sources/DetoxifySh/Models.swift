/// What `DetoxifyClient.analyze(_:model:)` returns, and `analyzeSegments(_:model:)` for each
/// segment.
public struct AnalyzeResult: Sendable, Hashable, Codable {
    /// The model that produced the scores.
    public var model: String
    public var scores: Scores

    public init(model: String, scores: Scores) {
        self.model = model
        self.scores = scores
    }
}

/// Probabilities from 0 to 1 that the text is each of these. `toxicity` is always there. Each
/// of the others is there when the answer had it and nil when it had not: today the default
/// model (`original`) answers with the first six, `unbiased` with all seven, and another may
/// answer with `toxicity` alone.
///
/// Encoded and decoded with the API's names (`severe_toxicity`, `identity_attack`), so a result
/// can be stored or passed on in the same shape the API uses; a score that is nil is left out.
public struct Scores: Sendable, Hashable, Codable {
    public var toxicity: Double
    public var severeToxicity: Double?
    public var obscene: Double?
    public var threat: Double?
    public var insult: Double?
    public var identityAttack: Double?
    public var sexualExplicit: Double?

    public init(
        toxicity: Double,
        severeToxicity: Double? = nil,
        obscene: Double? = nil,
        threat: Double? = nil,
        insult: Double? = nil,
        identityAttack: Double? = nil,
        sexualExplicit: Double? = nil
    ) {
        self.toxicity = toxicity
        self.severeToxicity = severeToxicity
        self.obscene = obscene
        self.threat = threat
        self.insult = insult
        self.identityAttack = identityAttack
        self.sexualExplicit = sexualExplicit
    }

    /// `toxicity` must be a number. Each of the others is read when it is one and is nil
    /// otherwise: a model may not have it, or may one day send something else under its name.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func optional(_ key: CodingKeys) -> Double? {
            try? container.decode(Double.self, forKey: key)
        }
        toxicity = try container.decode(Double.self, forKey: .toxicity)
        severeToxicity = optional(.severeToxicity)
        obscene = optional(.obscene)
        threat = optional(.threat)
        insult = optional(.insult)
        identityAttack = optional(.identityAttack)
        sexualExplicit = optional(.sexualExplicit)
    }

    /// Makes each score the higher of its own and `other`'s. Only the scores this one has:
    /// one the model does not return stays nil.
    mutating func raise(to other: Scores) {
        func higher(_ score: Double?, _ other: Double?) -> Double? {
            guard let score, let other else { return score }
            return max(score, other)
        }
        toxicity = max(toxicity, other.toxicity)
        severeToxicity = higher(severeToxicity, other.severeToxicity)
        obscene = higher(obscene, other.obscene)
        threat = higher(threat, other.threat)
        insult = higher(insult, other.insult)
        identityAttack = higher(identityAttack, other.identityAttack)
        sexualExplicit = higher(sexualExplicit, other.sexualExplicit)
    }

    /// Every score under the API's name for it, in the API's order.
    var inOrder: [(name: String, score: Double?)] {
        [
            (CodingKeys.toxicity.rawValue, toxicity),
            (CodingKeys.severeToxicity.rawValue, severeToxicity),
            (CodingKeys.obscene.rawValue, obscene),
            (CodingKeys.threat.rawValue, threat),
            (CodingKeys.insult.rawValue, insult),
            (CodingKeys.identityAttack.rawValue, identityAttack),
            (CodingKeys.sexualExplicit.rawValue, sexualExplicit),
        ]
    }

    enum CodingKeys: String, CodingKey {
        case toxicity
        case severeToxicity = "severe_toxicity"
        case obscene
        case threat
        case insult
        case identityAttack = "identity_attack"
        case sexualExplicit = "sexual_explicit"
    }
}

/// What `DetoxifyClient.submit(_:environment:model:)` answers with: where the result will be.
public struct Submission: Sendable, Hashable, Codable {
    /// The result's id: what `getResult(_:)` takes, and what a webhook's delivery names.
    public var id: String
    /// Always `pending`: the text has been taken, not scored.
    public var status: String
    public var environment: String

    public init(id: String, status: String, environment: String) {
        self.id = id
        self.status = status
        self.environment = environment
    }
}

/// The result of an asynchronous call, as `DetoxifyClient.getResult(_:)` finds it: not scored
/// yet, scored, or failed.
public enum AsyncResult: Sendable, Hashable {
    /// Not scored yet.
    case pending(id: String)
    /// Scored: `result` is what `analyze` would have answered.
    case completed(id: String, result: AnalyzeResult)
    /// It could not be scored: one of the API's error codes, and its meaning.
    case failed(id: String, code: String, message: String)

    /// The result's id, whatever its state.
    public var id: String {
        switch self {
        case .pending(let id), .completed(let id, _), .failed(let id, _, _): id
        }
    }
}

extension AsyncResult: Decodable {
    /// As the API writes it: `id` and `status`, with `result` when completed and `error`
    /// when failed. A completed one without a result, a failed one without an error and any
    /// other status are not a result.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        switch try container.decode(String.self, forKey: .status) {
        case "pending":
            self = .pending(id: id)
        case "completed":
            self = .completed(
                id: id, result: try container.decode(AnalyzeResult.self, forKey: .result))
        case "failed":
            let error = try container.decode(FailureBody.self, forKey: .error)
            self = .failed(id: id, code: error.code, message: error.message)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .status, in: container, debugDescription: "Not a result's status.")
        }
    }

    private enum CodingKeys: String, CodingKey { case id, status, result, error }
}
