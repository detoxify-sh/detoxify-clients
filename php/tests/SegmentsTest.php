<?php

declare(strict_types=1);

namespace DetoxifySh\Tests;

use DetoxifySh\Client;
use DetoxifySh\Segments;
use PHPUnit\Framework\TestCase;

final class SegmentsTest extends TestCase
{
    public function testCountsInUtf16CodeUnitsNotBytesOrCharacters(): void
    {
        self::assertSame(0, Segments::length(''));
        self::assertSame(5, Segments::length('hello'));
        // Two and three bytes are one unit each; four bytes are a surrogate pair.
        self::assertSame(3, Segments::length('é€a'));
        self::assertSame(2, Segments::length('😀'));
        self::assertSame(5, Segments::length('a😀😀'));
    }

    public function testLeavesATextThatFitsAloneWhateverIsInIt(): void
    {
        foreach (['', 'hi', '   ', str_repeat('a', Client::MAX_TEXT_LENGTH)] as $text) {
            self::assertSame([$text], Segments::of($text));
        }
        // More bytes than the limit, but not more code units.
        $accented = str_repeat('é', Client::MAX_TEXT_LENGTH);
        self::assertSame([$accented], Segments::of($accented));
        $emoji = str_repeat('😀', intdiv(Client::MAX_TEXT_LENGTH, 2));
        self::assertSame([$emoji], Segments::of($emoji));
    }

    public function testCutsAfterTheLastSentenceThatFitsThenAfterTheLastWordThenAtTheLimit(): void
    {
        self::assertSame(
            ['One two.', ' Three four!', ' Five six?', ' Seven'],
            Segments::of('One two. Three four! Five six? Seven', 12),
        );
        self::assertSame(['alpha beta ', 'gamma delta'], Segments::of('alpha beta gamma delta', 12));
        self::assertSame(['abcd', 'efgh', 'ij'], Segments::of('abcdefghij', 4));
    }

    public function testCutsAfterASentenceWhoseSpaceIsTheFirstCharacterBeyondTheLimit(): void
    {
        self::assertSame(['abc.', ' def'], Segments::of('abc. def', 4));
    }

    public function testDoesNotTakeAFullStopInsideAWordOrNumberForASentencesEnd(): void
    {
        self::assertSame(['v1.2.3 costs ', '4.50 today ok'], Segments::of('v1.2.3 costs 4.50 today ok', 16));
    }

    public function testNeverPartsTheTwoHalvesOfOneCharacter(): void
    {
        self::assertSame(['a😀', '😀😀', '😀😀'], Segments::of('a' . str_repeat('😀', 5), 4));
    }

    public function testNeverCutsInsideACharacterOfSeveralBytes(): void
    {
        self::assertSame(['éé€', '€éé', '€'], Segments::of('éé€€éé€', 3));
    }

    public function testLeavesOutSegmentsThatAreOnlyWhitespaceAndSendsAnAllBlankTextWhole(): void
    {
        self::assertSame(['word '], Segments::of('word ' . str_repeat(' ', 10), 5));
        self::assertSame([str_repeat(" \n\t ", 4)], Segments::of(str_repeat(" \n\t ", 4), 5));
    }

    public function testLosesNothingButBlankSegments(): void
    {
        $text = str_repeat('The quick brown fox. Jumps over! The lazy dog? ', 2_000);
        $segments = Segments::of($text);

        self::assertSame($text, implode('', $segments));
        foreach ($segments as $segment) {
            self::assertLessThanOrEqual(Client::MAX_TEXT_LENGTH, Segments::length($segment));
        }
    }

    public function testRefusesALimitWithNoRoomForOneCharacter(): void
    {
        $this->expectException(\InvalidArgumentException::class);
        Segments::of('abc', 1);
    }
}
