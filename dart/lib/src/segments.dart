/// The longest text the API takes in one request, in UTF-16 code units (a `String`'s `length`).
const maxTextLength = 20000;

const _space = 0x20;
const _tab = 0x09;
const _lineFeed = 0x0a;
const _carriageReturn = 0x0d;
const _fullStop = 0x2e;
const _exclamationMark = 0x21;
const _questionMark = 0x3f;

bool _isSpace(int unit) =>
    unit == _space ||
    unit == _tab ||
    unit == _lineFeed ||
    unit == _carriageReturn;

bool _isBlank(String segment) => segment.codeUnits.every(_isSpace);

/// Where the segment starting at [start] ends: the best place to cut within [limit].
int _cutOf(String text, int start, int limit) {
  var afterSpace = -1;

  // Only called while more than `limit` remains, so `at + 1` is always inside the text.
  for (var at = start + limit - 1; at >= start; at--) {
    final unit = text.codeUnitAt(at);

    // After the last sentence that fits.
    if ((unit == _fullStop ||
            unit == _exclamationMark ||
            unit == _questionMark) &&
        _isSpace(text.codeUnitAt(at + 1))) {
      return at + 1;
    }
    if (afterSpace == -1 && _isSpace(unit)) afterSpace = at + 1;
  }
  // Failing that, after the last word that fits.
  if (afterSpace != -1) return afterSpace;

  // Failing that, at the limit, but never between the two halves of one character.
  final end = start + limit;
  final last = text.codeUnitAt(end - 1);

  return last >= 0xd800 && last <= 0xdbff ? end - 1 : end;
}

/// A text as the segments it is sent in: itself when it is no longer than [limit], otherwise
/// pieces of at most [limit], each cut after a sentence where one ends in reach, else after a
/// word, else at the limit. Pieces that are only whitespace are left out.
List<String> segmentsOf(String text, [int limit = maxTextLength]) {
  if (text.length <= limit) return [text];
  final segments = <String>[];
  var start = 0;

  while (text.length - start > limit) {
    final cut = _cutOf(text, start, limit);

    segments.add(text.substring(start, cut));
    start = cut;
  }
  segments.add(text.substring(start));

  final kept = [
    for (final segment in segments)
      if (!_isBlank(segment)) segment
  ];

  // A text that is all whitespace is sent as it is, for the API to refuse.
  return kept.isEmpty ? [text] : kept;
}
