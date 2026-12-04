package sh.detoxify.client;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** How a text too long for one request is cut into the segments it is sent in. */
final class Segments {
  private Segments() {}

  /**
   * A text as the segments it is sent in: itself when it is no longer than {@code limit},
   * otherwise pieces of at most {@code limit}, each cut after a sentence where one ends in
   * reach, else after a word, else at the limit. Pieces that are only whitespace are left out.
   * Lengths are a String's own: UTF-16 code units, as the API counts them.
   */
  static List<String> of(String text, int limit) {
    if (text.length() <= limit) return Collections.singletonList(text);
    List<String> segments = new ArrayList<>();
    int start = 0;

    while (text.length() - start > limit) {
      int cut = cutOf(text, start, limit);

      if (!isBlank(text, start, cut)) segments.add(text.substring(start, cut));
      start = cut;
    }
    if (!isBlank(text, start, text.length())) segments.add(text.substring(start));

    // A text that is all whitespace is sent as it is, for the API to refuse.
    return segments.isEmpty() ? Collections.singletonList(text) : segments;
  }

  /** Where the segment starting at {@code start} ends: the best place to cut within {@code limit}. */
  private static int cutOf(String text, int start, int limit) {
    int afterSpace = -1;

    // More than limit remains, so there is always a character after the last one looked at.
    for (int at = start + limit - 1; at >= start; at--) {
      char character = text.charAt(at);

      // After the last sentence that fits.
      if ((character == '.' || character == '!' || character == '?')
          && isSpace(text.charAt(at + 1))) {
        return at + 1;
      }
      if (afterSpace == -1 && isSpace(character)) afterSpace = at + 1;
    }
    // Failing that, after the last word that fits.
    if (afterSpace != -1) return afterSpace;

    // Failing that, at the limit, but never between the two halves of one character.
    int end = start + limit;

    return Character.isHighSurrogate(text.charAt(end - 1)) ? end - 1 : end;
  }

  // Not Character.isWhitespace: every client cuts at these four only, so all cut alike.
  private static boolean isSpace(char character) {
    return character == ' ' || character == '\t' || character == '\n' || character == '\r';
  }

  private static boolean isBlank(String text, int from, int to) {
    for (int at = from; at < to; at++) if (!isSpace(text.charAt(at))) return false;
    return true;
  }
}
