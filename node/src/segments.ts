/** The longest text the API takes in one request, in UTF-16 code units (a string's `length`). */
export const MAX_TEXT_LENGTH = 20_000;

const isSpace = (character: string | undefined) =>
  character === " " || character === "\t" || character === "\n" || character === "\r";

const isBlank = (segment: string) => {
  for (let at = 0; at < segment.length; at++) if (!isSpace(segment[at])) return false;

  return true;
};

/** Where the segment starting at `start` ends: the best place to cut within `limit`. */
function cutOf(text: string, start: number, limit: number): number {
  let afterSpace = -1;

  for (let at = start + limit - 1; at >= start; at--) {
    const character = text[at];

    // After the last sentence that fits.
    if ((character === "." || character === "!" || character === "?") && isSpace(text[at + 1])) {
      return at + 1;
    }
    if (afterSpace === -1 && isSpace(character)) afterSpace = at + 1;
  }
  // Failing that, after the last word that fits.
  if (afterSpace !== -1) return afterSpace;

  // Failing that, at the limit, but never between the two halves of one character.
  const end = start + limit;
  const last = text.charCodeAt(end - 1);

  if (last < 0xd800 || last > 0xdbff) return end;

  // A limit smaller than one character still takes that character, so the text always ends.
  return end - 1 > start ? end - 1 : end + 1;
}

/**
 * A text as the segments it is sent in: itself when it is no longer than `limit`, otherwise
 * pieces of at most `limit`, each cut after a sentence where one ends in reach, else after
 * a word, else at the limit. Pieces that are only whitespace are left out.
 */
export function segmentsOf(text: string, limit: number = MAX_TEXT_LENGTH): string[] {
  if (text.length <= limit) return [text];
  const segments: string[] = [];
  let start = 0;

  while (text.length - start > limit) {
    const cut = cutOf(text, start, limit);

    segments.push(text.slice(start, cut));
    start = cut;
  }
  segments.push(text.slice(start));

  const kept = segments.filter((segment) => !isBlank(segment));

  // A text that is all whitespace is sent as it is, for the API to refuse.
  return kept.length > 0 ? kept : [text];
}
