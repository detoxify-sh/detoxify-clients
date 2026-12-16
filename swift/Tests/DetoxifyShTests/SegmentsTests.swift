import Foundation
import Testing

@testable import DetoxifySh

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Segments as their code units: Strings that differ only in normalization are equal, and
/// these tests are about exactly what is sent.
private func units(_ segments: [String]) -> [[UInt16]] { segments.map { Array($0.utf16) } }

@Suite struct SegmentsTests {
    @Test func leavesATextThatFitsAloneWhateverIsInIt() {
        let fitting = [
            "", "hi", "   ", String(repeating: "a", count: DetoxifyClient.maxTextLength),
        ]
        for text in fitting {
            #expect(units(segments(of: text)) == units([text]))
        }
    }

    @Test func cutsAfterTheLastSentenceThatFitsThenTheLastWordThenAtTheLimit() {
        #expect(
            segments(of: "One two. Three four! Five six? Seven", limit: 12) == [
                "One two.", " Three four!", " Five six?", " Seven",
            ])
        #expect(
            segments(of: "alpha beta gamma delta", limit: 12) == ["alpha beta ", "gamma delta"])
        #expect(segments(of: "abcdefghij", limit: 4) == ["abcd", "efgh", "ij"])
    }

    @Test func doesNotTakeAFullStopInsideAWordOrNumberForASentencesEnd() {
        #expect(
            segments(of: "v1.2.3 costs 4.50 today ok", limit: 16) == [
                "v1.2.3 costs ", "4.50 today ok",
            ])
    }

    @Test func neverPartsTheTwoHalvesOfOneCharacter() {
        let text = "a" + String(repeating: "😀", count: 5)
        #expect(units(segments(of: text, limit: 4)) == units(["a😀", "😀😀", "😀😀"]))
    }

    @Test func countsCodeUnitsNotCharacters() {
        // One Character, eight code units: a family joined by zero-width joiners is cut
        // between its people, not kept whole past the limit.
        let family = "👨\u{200D}👩\u{200D}👧"
        #expect(family.count == 1)
        #expect(segments(of: family + family, limit: 4).map(\.utf16.count) == [3, 3, 4, 4, 2])
        // "\r\n" is one Character too, and the cut may fall inside it.
        #expect(units(segments(of: "a\r\nb", limit: 2)) == units(["a\r", "\nb"]))
    }

    @Test func leavesOutSegmentsThatAreOnlyWhitespaceAndSendsAnAllBlankTextWhole() {
        let padded = "word " + String(repeating: " ", count: 10)
        #expect(segments(of: padded, limit: 5) == ["word "])
        let blank = String(repeating: " \n\t ", count: 4)
        #expect(units(segments(of: blank, limit: 5)) == units([blank]))
    }

    @Test func losesNothingButBlankSegments() {
        let text = String(
            repeating: "The quick brown fox. Jumps over! The lazy dog? ", count: 2_000)
        let pieces = segments(of: text)
        #expect(Array(pieces.joined().utf16) == Array(text.utf16))
        #expect(pieces.allSatisfy { $0.utf16.count <= DetoxifyClient.maxTextLength })
    }
}

@Suite struct LongTextTests {
    private static let long =
        String(repeating: "First part. ", count: 1_500)
        + String(repeating: "Second part. ", count: 1_000)

    private static func scores(_ toxicity: Double, _ insult: Double) -> Scores {
        Scores(
            toxicity: toxicity, severeToxicity: 0.1, obscene: 0.1, threat: 0.1, insult: insult,
            identityAttack: 0.1)
    }

    /// A client whose k-th request gets the k-th answer (the last repeating), and the texts
    /// it sent.
    private static func client(
        host: String, answers: [Scores], splitLongTexts: Bool = true
    ) -> (client: DetoxifyClient, sent: Locked<[String]>) {
        let sent = Locked<[String]>([])
        let session = StubProtocol.session(host: host) { request in
            let body = try JSONDecoder().decode([String: String].self, from: request.body)
            let index = sent.withValue { texts in
                texts.append(body["text"] ?? "")
                return texts.count - 1
            }
            let result = AnalyzeResult(
                model: "original", scores: answers[min(index, answers.count - 1)])
            return (200, [:], try JSONEncoder().encode(result))
        }
        let client = DetoxifyClient(
            apiKey: .given(nil),
            baseURL: URL(string: "https://\(host)")!,
            timeout: .seconds(5),
            maxRetries: 0,
            cache: .default,
            splitLongTexts: splitLongTexts,
            session: session,
            sleep: { _ in },
            now: monotonicNow
        )
        return (client, sent)
    }

    @Test func isSentInSegmentsAndAnalyzeReturnsEachScoresHighest() async throws {
        let (client, sent) = Self.client(
            host: "long-highest.test", answers: [Self.scores(0.9, 0.2), Self.scores(0.3, 0.7)])
        let result = try await client.analyze(Self.long)
        #expect(sent.current.count == 2)
        #expect(Array(sent.current.joined().utf16) == Array(Self.long.utf16))
        #expect(result == AnalyzeResult(model: "original", scores: Self.scores(0.9, 0.7)))
    }

    @Test func givesAnalyzeSegmentsOneResultPerSegmentAndAnArrayOfOneForAShortText() async throws {
        let (client, _) = Self.client(
            host: "long-segments.test", answers: [Self.scores(0.9, 0.2), Self.scores(0.3, 0.7)])
        #expect(
            try await client.analyzeSegments(Self.long) == [
                AnalyzeResult(model: "original", scores: Self.scores(0.9, 0.2)),
                AnalyzeResult(model: "original", scores: Self.scores(0.3, 0.7)),
            ])
        #expect(try await client.analyzeSegments("short").count == 1)
    }

    @Test func cachesEachSegmentSoARepeatSendsNothingAndTheCacheKeepsItsOwnCopies() async throws {
        let (client, sent) = Self.client(
            host: "long-cache.test", answers: [Self.scores(0.9, 0.2), Self.scores(0.3, 0.7)])
        var first = try await client.analyze(Self.long)
        first.scores.toxicity = 0
        #expect(try await client.analyze(Self.long).scores == Self.scores(0.9, 0.7))
        #expect(try await client.analyzeSegments(Self.long)[0].scores == Self.scores(0.9, 0.2))
        #expect(sent.current.count == 2)
    }

    @Test func stopsAtTheFirstError() async throws {
        let calls = Locked(0)
        let client = DetoxifyClient(
            apiKey: .given(nil),
            baseURL: URL(string: "https://long-error.test")!,
            timeout: .seconds(5),
            maxRetries: 0,
            cache: nil,
            session: StubProtocol.session(host: "long-error.test") { _ in
                calls.withValue { $0 += 1 }
                return (400, [:], errorBody("invalid_request"))
            },
            sleep: { _ in },
            now: monotonicNow
        )
        await #expect(throws: DetoxifyError.self) { try await client.analyzeSegments(Self.long) }
        #expect(calls.current == 1)
    }

    @Test func isSentWholeWithSplitLongTextsOff() async throws {
        let (client, sent) = Self.client(
            host: "long-off.test", answers: [Self.scores(0.1, 0.1)], splitLongTexts: false)
        #expect(try await client.analyzeSegments(Self.long).count == 1)
        #expect(units(sent.current) == units([Self.long]))
    }
}
