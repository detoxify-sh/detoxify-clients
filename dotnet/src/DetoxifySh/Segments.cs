using System.Collections.Generic;

namespace DetoxifySh
{
    /// <summary>How a text too long for one request is cut into the segments it is sent in.</summary>
    internal static class Segments
    {
        /// <summary>Where a text for this model is split: its own limit, or the default's for one unknown here.</summary>
        public static int LimitOf(string? model) =>
            model is not null && DetoxifyClient.MaxTextLengths.TryGetValue(model, out var limit) ? limit : DetoxifyClient.MaxTextLength;

        /// <summary>
        /// A text as the segments it is sent in: itself when it is no longer than <paramref name="limit"/>,
        /// otherwise pieces of at most <paramref name="limit"/>, each cut after a sentence where one ends
        /// in reach, else after a word, else at the limit. Pieces that are only whitespace are left out.
        /// </summary>
        public static IReadOnlyList<string> Of(string text, int limit = DetoxifyClient.MaxTextLength)
        {
            if (text.Length <= limit) return new[] { text };
            var kept = new List<string>();
            var start = 0;

            while (text.Length - start > limit)
            {
                var cut = CutOf(text, start, limit);
                Keep(kept, text.Substring(start, cut - start));
                start = cut;
            }
            Keep(kept, text.Substring(start));

            // A text that is all whitespace is sent as it is, for the API to refuse.
            return kept.Count > 0 ? kept : new List<string> { text };
        }

        // Only these four count as whitespace, as in every other client: char.IsWhiteSpace knows many more.
        private static bool IsSpace(char character) =>
            character == ' ' || character == '\t' || character == '\n' || character == '\r';

        private static void Keep(List<string> kept, string segment)
        {
            foreach (var character in segment)
            {
                if (IsSpace(character)) continue;
                kept.Add(segment);
                return;
            }
        }

        // Where the segment starting at `start` ends: the best place to cut within `limit`. More than
        // `limit` remains, so the character after the last one looked at is always there.
        private static int CutOf(string text, int start, int limit)
        {
            var afterSpace = -1;

            for (var at = start + limit - 1; at >= start; at--)
            {
                var character = text[at];

                // After the last sentence that fits.
                if ((character == '.' || character == '!' || character == '?') && IsSpace(text[at + 1])) return at + 1;
                if (afterSpace == -1 && IsSpace(character)) afterSpace = at + 1;
            }
            // Failing that, after the last word that fits.
            if (afterSpace != -1) return afterSpace;

            // Failing that, at the limit, but never between the two halves of one character.
            var end = start + limit;
            return char.IsHighSurrogate(text[end - 1]) ? end - 1 : end;
        }
    }
}
