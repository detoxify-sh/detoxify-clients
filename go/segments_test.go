package detoxify

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"unicode/utf16"
)

func TestATextThatFitsIsLeftAlone(t *testing.T) {
	for _, text := range []string{
		"", "hi", "   ", strings.Repeat("a", MaxTextLength),
		// Longer than the limit in bytes, but not in UTF-16 code units.
		strings.Repeat("é", MaxTextLength), strings.Repeat("😀", MaxTextLength/2),
		strings.Repeat(" ", MaxTextLength-1) + "€",
	} {
		if got := segmentsOf(text, MaxTextLength); !reflect.DeepEqual(got, []string{text}) {
			t.Errorf("a text of %d bytes became %d segments", len(text), len(got))
		}
	}
}

func TestCutsAfterASentenceThenAWordThenAtTheLimit(t *testing.T) {
	for _, c := range []struct {
		text  string
		limit int
		want  []string
	}{
		{"One two. Three four! Five six? Seven", 12,
			[]string{"One two.", " Three four!", " Five six?", " Seven"}},
		{"alpha beta gamma delta", 12, []string{"alpha beta ", "gamma delta"}},
		{"abcdefghij", 4, []string{"abcd", "efgh", "ij"}},
		// A full stop inside a word or number is not a sentence's end.
		{"v1.2.3 costs 4.50 today ok", 16, []string{"v1.2.3 costs ", "4.50 today ok"}},
		// A sentence may end on the limit's last character, its space just beyond.
		{"abc. def", 4, []string{"abc.", " def"}},
		{"ab\tcd\r\nef", 4, []string{"ab\t", "cd\r\n", "ef"}},
	} {
		if got := segmentsOf(c.text, c.limit); !reflect.DeepEqual(got, c.want) {
			t.Errorf("%q at %d: %q, want %q", c.text, c.limit, got, c.want)
		}
	}
}

func TestCountsInUTF16CodeUnitsAndNeverPartsACharacter(t *testing.T) {
	for _, c := range []struct {
		text  string
		limit int
		want  []string
	}{
		// Each emoji is four bytes and two code units; a cut at 4 would fall inside one.
		{"a" + strings.Repeat("😀", 5), 4, []string{"a😀", "😀😀", "😀😀"}},
		// Each of these is two or three bytes and one code unit.
		{"ééééé€€€€€", 4, []string{"éééé", "é€€€", "€€"}},
		{"é😀. é😀 é😀é", 5, []string{"é😀.", " é😀 ", "é😀é"}},
		// A byte that is not UTF-8 is sent as U+FFFD: one code unit.
		{"ab\xffcd", 4, []string{"ab\xffc", "d"}},
	} {
		if got := segmentsOf(c.text, c.limit); !reflect.DeepEqual(got, c.want) {
			t.Errorf("%q at %d: %q, want %q", c.text, c.limit, got, c.want)
		}
	}
}

func TestBlankSegmentsAreLeftOutAndAnAllBlankTextIsSentWhole(t *testing.T) {
	if got := segmentsOf("word "+strings.Repeat(" ", 10), 5); !reflect.DeepEqual(got, []string{"word "}) {
		t.Errorf("%q", got)
	}
	blank := strings.Repeat(" \n\t ", 4)
	if got := segmentsOf(blank, 5); !reflect.DeepEqual(got, []string{blank}) {
		t.Errorf("%q", got)
	}
}

func TestNothingIsLostButBlankSegments(t *testing.T) {
	text := strings.Repeat("The quick brown fox. Jumps over! The lazy dog? 😀 ", 2000)
	segments := segmentsOf(text, MaxTextLength)

	if strings.Join(segments, "") != text {
		t.Error("the segments joined are not the text")
	}
	for i, segment := range segments {
		if units := len(utf16.Encode([]rune(segment))); units > MaxTextLength {
			t.Errorf("segment %d has %d UTF-16 code units", i, units)
		}
	}
}

var longText = strings.Repeat("First part. ", 1500) + strings.Repeat("Second part. ", 1000)

func scoresOf(toxicity, insult float64) Scores {
	return Scores{Toxicity: toxicity, SevereToxicity: 0.1, Obscene: 0.1, Threat: 0.1,
		Insult: insult, IdentityAttack: 0.1}
}

// segmentServer answers each request with the next of answers (the last repeating) and
// records the texts sent.
func segmentServer(t *testing.T, answers ...Scores) (*httptest.Server, *[]string) {
	t.Helper()
	sent := &[]string{}
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Text string `json:"text"`
		}
		raw, _ := io.ReadAll(r.Body)
		json.Unmarshal(raw, &body)
		*sent = append(*sent, body.Text)
		if strings.HasPrefix(body.Text, "refuse me") {
			failing(400, "invalid_request")(w, r)
			return
		}
		json.NewEncoder(w).Encode(AnalyzeResult{
			Model:  fmt.Sprintf("model-%d", len(*sent)),
			Scores: answers[min(len(*sent), len(answers))-1],
		})
	}))
	t.Cleanup(s.Close)
	return s, sent
}

func TestALongTextIsSentInSegmentsAndAnalyzeReturnsEachScoresHighest(t *testing.T) {
	s, sent := segmentServer(t, scoresOf(0.9, 0.2), scoresOf(0.3, 0.7))
	result, err := New(WithBaseURL(s.URL), WithAPIKey("")).Analyze(context.Background(), longText)

	if err != nil {
		t.Fatal(err)
	}
	if len(*sent) != 2 || strings.Join(*sent, "") != longText {
		t.Errorf("%d requests, which joined are the text: %v",
			len(*sent), strings.Join(*sent, "") == longText)
	}
	// The model is the first segment's.
	if want := (AnalyzeResult{Model: "model-1", Scores: scoresOf(0.9, 0.7)}); *result != want {
		t.Errorf("%+v, want %+v", *result, want)
	}
}

func TestAnalyzeSegmentsReturnsAResultPerSegment(t *testing.T) {
	s, _ := segmentServer(t, scoresOf(0.9, 0.2), scoresOf(0.3, 0.7))
	client := New(WithBaseURL(s.URL), WithAPIKey(""))

	results, err := client.AnalyzeSegments(context.Background(), longText)
	want := []AnalyzeResult{
		{Model: "model-1", Scores: scoresOf(0.9, 0.2)},
		{Model: "model-2", Scores: scoresOf(0.3, 0.7)},
	}
	if err != nil || !reflect.DeepEqual(results, want) {
		t.Errorf("%+v, error %v", results, err)
	}
	// Always a slice, of one for a text that fits.
	if results, err := client.AnalyzeSegments(context.Background(), "short"); err != nil || len(results) != 1 {
		t.Errorf("%+v, error %v", results, err)
	}
}

func TestEachSegmentIsCachedAndTheCacheKeepsItsOwnCopies(t *testing.T) {
	s, sent := segmentServer(t, scoresOf(0.9, 0.2), scoresOf(0.3, 0.7))
	client := New(WithBaseURL(s.URL), WithAPIKey(""))

	first, _ := client.Analyze(context.Background(), longText)
	first.Scores.Toxicity = 0
	again, _ := client.Analyze(context.Background(), longText)
	if again.Scores != scoresOf(0.9, 0.7) {
		t.Errorf("%+v: a caller's change to a result reached the cache", again.Scores)
	}
	// Taking the highest of each score for Analyze must not have raised the cached first
	// segment's own.
	segments, _ := client.AnalyzeSegments(context.Background(), longText)
	if segments[0].Scores != scoresOf(0.9, 0.2) {
		t.Errorf("%+v: the first segment's cached result was changed", segments[0].Scores)
	}
	segments[1].Scores.Insult = 0
	if segments, _ := client.AnalyzeSegments(context.Background(), longText); segments[1].Scores != scoresOf(0.3, 0.7) {
		t.Errorf("%+v: a caller's change to a segment's result reached the cache", segments[1].Scores)
	}
	if len(*sent) != 2 {
		t.Errorf("%d requests, want 2", len(*sent))
	}
}

func TestALongTextIsSentWholeWithSplittingOff(t *testing.T) {
	s, sent := segmentServer(t, scoresOf(0.1, 0.1))
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithSplitLongTexts(false))

	results, err := client.AnalyzeSegments(context.Background(), longText)
	if err != nil || len(results) != 1 {
		t.Errorf("%d results, error %v", len(results), err)
	}
	if !reflect.DeepEqual(*sent, []string{longText}) {
		t.Errorf("%d requests, want the text whole in one", len(*sent))
	}
}

func TestTheFirstSegmentsErrorEndsTheCall(t *testing.T) {
	s, sent := segmentServer(t, scoresOf(0.1, 0.1))
	client := New(WithBaseURL(s.URL), WithAPIKey(""))
	// Three segments, the second of which the server refuses.
	text := strings.Repeat("a", MaxTextLength-1) + " refuse me " + strings.Repeat("b", MaxTextLength) + " last"

	results, err := client.AnalyzeSegments(context.Background(), text)
	var invalid *InvalidRequestError
	if !errors.As(err, &invalid) || results != nil {
		t.Errorf("%d results, error %v", len(results), err)
	}
	if len(*sent) != 2 {
		t.Errorf("%d requests, want 2: nothing is sent after an error", len(*sent))
	}
}
