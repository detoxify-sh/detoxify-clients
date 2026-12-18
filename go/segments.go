package detoxify

import (
	"strings"
	"unicode/utf8"
)

// MaxTextLength is the longest text the API takes in one request when no model is named. It
// is counted in UTF-16 code units, as the API counts: a character above U+FFFF (most emoji)
// counts 2, and every other character 1, however many bytes it takes in a Go string.
const MaxTextLength = 12_000

// The longest text each model takes. A model that costs more to run takes less at once.
var maxTextLengths = map[string]int{
	originalModel:  MaxTextLength,
	"unbiased":     2_000,
	"multilingual": 12_000,
	"textdetox":    1_500,
	"granite":      12_000,
}

// MaxTextLengthOf is the longest text a model takes in one request, counted as MaxTextLength
// is, and so where a text for it is split: the model's own limit, or MaxTextLength for no
// model ("") and for one this client does not know.
func MaxTextLengthOf(model string) int {
	if limit, known := maxTextLengths[model]; known {
		return limit
	}
	return MaxTextLength
}

// The characters a segment may be cut after, and that a segment made only of is not sent.
const spaces = " \t\n\r"

func isSpace(character byte) bool {
	return character == ' ' || character == '\t' || character == '\n' || character == '\r'
}

// cutOf returns how many bytes of text its first segment takes: the best place to cut within
// limit UTF-16 code units, or 0 if the whole of text fits in them.
//
// Every character it looks for is ASCII, and in UTF-8 an ASCII byte is never part of a
// longer character, so they are compared as bytes.
func cutOf(text string, limit int) int {
	afterSentence, afterSpace := 0, 0
	at, units := 0, 0

	for at < len(text) {
		// Bytes that are not valid UTF-8 are each sent as U+FFFD, one unit, which is how
		// they decode here.
		character, size := utf8.DecodeRuneInString(text[at:])
		width := 1
		if character > 0xFFFF {
			width = 2
		}
		// At the limit, or one unit sooner rather than part a character that takes two.
		if units+width > limit {
			break
		}
		at += size
		units += width

		switch text[at-1] {
		case '.', '!', '?':
			if at < len(text) && isSpace(text[at]) {
				afterSentence = at
			}
		case ' ', '\t', '\n', '\r':
			afterSpace = at
		}
	}

	switch {
	case at == len(text):
		return 0
	case afterSentence > 0:
		// After the last sentence that fits.
		return afterSentence
	case afterSpace > 0:
		// Failing that, after the last word that fits.
		return afterSpace
	}
	return at
}

// segmentsOf returns a text as the segments it is sent in: itself when it is no longer than
// limit, otherwise pieces of at most limit, each cut after a sentence where one ends in
// reach, else after a word, else at the limit. Pieces that are only whitespace are left out.
func segmentsOf(text string, limit int) []string {
	// A character takes at least as many bytes as UTF-16 code units, so a text this short in
	// bytes needs no counting.
	if len(text) <= limit {
		return []string{text}
	}
	var segments []string
	rest := text

	for {
		cut := cutOf(rest, limit)
		if cut == 0 {
			break
		}
		segments = append(segments, rest[:cut])
		rest = rest[cut:]
	}
	segments = append(segments, rest)
	if len(segments) == 1 {
		return segments
	}

	kept := segments[:0]
	for _, segment := range segments {
		if strings.Trim(segment, spaces) != "" {
			kept = append(kept, segment)
		}
	}
	// A text that is all whitespace is sent as it is, for the API to refuse.
	if len(kept) == 0 {
		return []string{text}
	}
	return kept
}
