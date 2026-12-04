/// What `DetoxifyClient.analyze(_:)` returns, and `analyzeSegments(_:)` for each segment.
public struct AnalyzeResult: Sendable, Hashable, Codable {
    /// The model that produced the scores.
    public var model: String
    public var scores: Scores

    public init(model: String, scores: Scores) {
        self.model = model
        self.scores = scores
    }
}

/// Probabilities from 0 to 1 that the text is each of these.
///
/// Encoded and decoded with the API's names (`severe_toxicity`, `identity_attack`), so a result
/// can be stored or passed on in the same shape the API uses.
public struct Scores: Sendable, Hashable, Codable {
    public var toxicity: Double
    public var severeToxicity: Double
    public var obscene: Double
    public var threat: Double
    public var insult: Double
    public var identityAttack: Double

    public init(
        toxicity: Double,
        severeToxicity: Double,
        obscene: Double,
        threat: Double,
        insult: Double,
        identityAttack: Double
    ) {
        self.toxicity = toxicity
        self.severeToxicity = severeToxicity
        self.obscene = obscene
        self.threat = threat
        self.insult = insult
        self.identityAttack = identityAttack
    }

    /// Makes each score the higher of its own and `other`'s.
    mutating func raise(to other: Scores) {
        toxicity = max(toxicity, other.toxicity)
        severeToxicity = max(severeToxicity, other.severeToxicity)
        obscene = max(obscene, other.obscene)
        threat = max(threat, other.threat)
        insult = max(insult, other.insult)
        identityAttack = max(identityAttack, other.identityAttack)
    }

    enum CodingKeys: String, CodingKey {
        case toxicity
        case severeToxicity = "severe_toxicity"
        case obscene
        case threat
        case insult
        case identityAttack = "identity_attack"
    }
}
