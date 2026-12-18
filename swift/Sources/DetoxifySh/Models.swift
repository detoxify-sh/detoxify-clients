/// What `DetoxifyClient.analyze(_:model:)` returns, and `analyzeSegments(_:model:)` for each
/// segment.
public struct AnalyzeResult: Sendable, Hashable, Codable {
    /// The model whose answer always has every score.
    static let originalModel = "original"

    /// The model that produced the scores.
    public var model: String
    public var scores: Scores

    public init(model: String, scores: Scores) {
        self.model = model
        self.scores = scores
    }

    /// Reads the API's answer with its checks: the default model must have its six scores;
    /// any other must have `toxicity`. Either has whichever of the rest it sent as numbers.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        model = try container.decode(String.self, forKey: .model)
        scores = try container.decode(Scores.self, forKey: .scores)
        if model == Self.originalModel, scores.ofOriginal.contains(where: { $0.score == nil }) {
            throw DecodingError.dataCorruptedError(
                forKey: .scores, in: container,
                debugDescription: "The model \(Self.originalModel) has all six scores.")
        }
    }
}

/// Probabilities from 0 to 1 that the text is each of these. Which there are depends on the
/// model: the default model (`original`) has the first six, `unbiased` has all seven, and
/// another may have only `toxicity`, the rest then being nil.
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
        ofOriginal + [(CodingKeys.sexualExplicit.rawValue, sexualExplicit)]
    }

    /// The six `original` always answers with; `sexual_explicit` is another model's.
    var ofOriginal: [(name: String, score: Double?)] {
        [
            (CodingKeys.toxicity.rawValue, toxicity),
            (CodingKeys.severeToxicity.rawValue, severeToxicity),
            (CodingKeys.obscene.rawValue, obscene),
            (CodingKeys.threat.rawValue, threat),
            (CodingKeys.insult.rawValue, insult),
            (CodingKeys.identityAttack.rawValue, identityAttack),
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
