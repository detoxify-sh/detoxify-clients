extension DetoxifyClient {
    /// The longest text the API takes in one request when no model is named: 12,000 UTF-16
    /// code units (`text.utf16.count`). That is not `text.count`, which counts `Character`s:
    /// an emoji is one `Character` and two or more code units.
    public static let maxTextLength = 12_000

    /// The longest text each model takes, counted the same way. A model that costs more to
    /// run takes less at once.
    public static let maxTextLengths: [String: Int] = [
        "detoxify": maxTextLength,
        "unbiased": 2_000,
        "multilingual": 12_000,
        "textdetox": 1_500,
        "granite": 12_000,
    ]

    /// Where a text for this model is split: its own limit, or `maxTextLength` with no model
    /// or one unknown here.
    public static func maxTextLength(for model: String?) -> Int {
        model.flatMap { maxTextLengths[$0] } ?? maxTextLength
    }
}

// Everything here works on UTF-16 code units, because that is what the API counts. A cut made
// there after an ASCII character, or kept off the middle of a surrogate pair, is always between
// two Unicode scalars, so the pieces are whole Strings and join back into the text.

private func isSpace(_ unit: UInt16) -> Bool {
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D
}

private func endsSentence(_ unit: UInt16) -> Bool {
    unit == 0x2E || unit == 0x21 || unit == 0x3F
}

/// Where the segment starting at `start` ends: the best place to cut within `limit`. More
/// than `limit` code units must remain.
private func cut(of units: [UInt16], from start: Int, limit: Int) -> Int {
    var afterSpace: Int?
    for at in stride(from: start + limit - 1, through: start, by: -1) {
        let unit = units[at]
        // After the last sentence that fits.
        if endsSentence(unit), isSpace(units[at + 1]) { return at + 1 }
        if afterSpace == nil, isSpace(unit) { afterSpace = at + 1 }
    }
    // Failing that, after the last word that fits.
    if let afterSpace { return afterSpace }

    // Failing that, at the limit, but never between the two halves of one character.
    let end = start + limit
    return (0xD800...0xDBFF).contains(units[end - 1]) ? end - 1 : end
}

/// A text as the segments it is sent in: itself when it is no longer than `limit`, otherwise
/// pieces of at most `limit`, each cut after a sentence where one ends in reach, else after
/// a word, else at the limit. Pieces that are only whitespace are left out.
func segments(of text: String, limit: Int = DetoxifyClient.maxTextLength) -> [String] {
    // At 1, a surrogate pair could never be passed.
    precondition(limit >= 2, "limit must be 2 or more.")
    let units = Array(text.utf16)
    if units.count <= limit { return [text] }

    var segments: [String] = []
    var start = 0
    func keep(_ piece: ArraySlice<UInt16>) {
        if !piece.allSatisfy(isSpace) { segments.append(String(decoding: piece, as: UTF16.self)) }
    }
    while units.count - start > limit {
        let end = cut(of: units, from: start, limit: limit)
        keep(units[start..<end])
        start = end
    }
    keep(units[start...])

    // A text that is all whitespace is sent as it is, for the API to refuse.
    return segments.isEmpty ? [text] : segments
}
