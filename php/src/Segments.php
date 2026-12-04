<?php

declare(strict_types=1);

namespace DetoxifySh;

/**
 * How a text too long for one request is cut into the segments it is sent in.
 *
 * The API counts a text in UTF-16 code units, where a character beyond U+FFFF (most emoji)
 * counts 2. A PHP string is UTF-8 bytes, so lengths here are worked out from the bytes rather
 * than taken from `strlen()` or `mb_strlen()`, neither of which is that count.
 */
final class Segments
{
    /** The characters a segment may be cut after, and which alone do not make a segment. */
    private const SPACES = " \t\n\r";

    /** The length of UTF-8 text as the API counts it: in UTF-16 code units. */
    public static function length(string $text): int
    {
        $units = 0;
        // Every byte but a continuation byte starts a character, and a character of four bytes
        // is one beyond U+FFFF, which UTF-16 writes as two units.
        foreach (count_chars($text, 1) as $byte => $count) {
            if ($byte < 0x80 || $byte >= 0xC0) {
                $units += $byte >= 0xF0 ? 2 * $count : $count;
            }
        }

        return $units;
    }

    /**
     * A text as the segments it is sent in: itself when it is no longer than `$limit`,
     * otherwise pieces of at most `$limit`, each cut after a sentence where one ends in reach,
     * else after a word, else at the limit. Pieces that are only whitespace are left out.
     *
     * @param string $text Valid UTF-8.
     * @param int $limit In UTF-16 code units; at least 2, so that any one character fits.
     * @return list<string>
     */
    public static function of(string $text, int $limit = Client::MAX_TEXT_LENGTH): array
    {
        if ($limit < 2) {
            throw new \InvalidArgumentException('A segment must have room for one character: a limit of at least 2.');
        }
        $size = strlen($text);
        // A text has at least as many bytes as UTF-16 code units, so this one fits uncounted.
        if ($size <= $limit) {
            return [$text];
        }

        $segments = [];
        $start = 0;
        while (true) {
            $cut = self::cutOf($text, $start, $limit);
            if ($cut === null) {
                break;
            }
            $segments[] = substr($text, $start, $cut - $start);
            $start = $cut;
        }
        $segments[] = substr($text, $start);

        $kept = array_values(array_filter(
            $segments,
            static fn (string $segment): bool => trim($segment, self::SPACES) !== '',
        ));

        // A text that is all whitespace is sent as it is, for the API to refuse.
        return $kept !== [] ? $kept : [$text];
    }

    /**
     * The byte offset at which the segment starting at `$start` ends: the best place to cut
     * within `$limit` code units. Null when what remains fits, and so is not cut.
     */
    private static function cutOf(string $text, int $start, int $limit): ?int
    {
        $size = strlen($text);
        $afterSentence = null;
        $afterSpace = null;
        $units = 0;
        $at = $start;

        // Walks whole characters, so a cut can only fall between two of them. The characters
        // looked for are ASCII, which in UTF-8 never appear as part of another character.
        while ($at < $size && $units < $limit) {
            $byte = ord($text[$at]);
            $bytes = $byte < 0x80 ? 1 : ($byte < 0xE0 ? 2 : ($byte < 0xF0 ? 3 : 4));
            $width = $bytes === 4 ? 2 : 1;
            // Its second half would be past the limit: cut one unit sooner rather than part it.
            if ($units + $width > $limit) {
                break;
            }
            if ($bytes === 1) {
                $character = $text[$at];
                if (str_contains(self::SPACES, $character)) {
                    $afterSpace = $at + 1;
                } elseif (
                    ($character === '.' || $character === '!' || $character === '?')
                    && $at + 1 < $size && str_contains(self::SPACES, $text[$at + 1])
                ) {
                    $afterSentence = $at + 1;
                }
            }
            $units += $width;
            $at += $bytes;
        }
        if ($at >= $size) {
            return null;
        }

        // After the last sentence that fits; failing that, after the last word; failing that,
        // at the limit.
        return $afterSentence ?? $afterSpace ?? $at;
    }
}
