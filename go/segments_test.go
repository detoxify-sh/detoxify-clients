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

var longText = strings.Repeat("First part. ", 900) + strings.Repeat("Second part. ", 600)

func scoresOf(toxicity, insult float64) Scores {
	return allScores(toxicity, 0.1, 0.1, 0.1, insult, 0.1)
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
	if want := (AnalyzeResult{Model: "model-1", Scores: scoresOf(0.9, 0.7)}); !reflect.DeepEqual(*result, want) {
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
	*first.Scores.Insult = 0
	again, _ := client.Analyze(context.Background(), longText)
	if !reflect.DeepEqual(again.Scores, scoresOf(0.9, 0.7)) {
		t.Errorf("%+v: a caller's change to a result reached the cache", again.Scores)
	}
	// Taking the highest of each score for Analyze must not have raised the cached first
	// segment's own.
	segments, _ := client.AnalyzeSegments(context.Background(), longText)
	if !reflect.DeepEqual(segments[0].Scores, scoresOf(0.9, 0.2)) {
		t.Errorf("%+v: the first segment's cached result was changed", segments[0].Scores)
	}
	*segments[1].Scores.Insult = 0
	if segments, _ := client.AnalyzeSegments(context.Background(), longText); !reflect.DeepEqual(segments[1].Scores, scoresOf(0.3, 0.7)) {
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

func TestATextIsSplitAtTheLimitOfTheModelInForce(t *testing.T) {
	if MaxTextLengthOf("") != MaxTextLength || MaxTextLengthOf("a-later-model") != MaxTextLength {
		t.Errorf("no model splits at %d and one unknown here at %d, want %d for both",
			MaxTextLengthOf(""), MaxTextLengthOf("a-later-model"), MaxTextLength)
	}
	limit := MaxTextLengthOf("textdetox")
	if limit >= MaxTextLength {
		t.Fatalf("textdetox takes %d, which is no less than the default", limit)
	}
	s, bodies := modelServer(t)
	ctx := context.Background()
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCache(nil))
	// Too long for textdetox, and short enough for the default model.
	text := strings.Repeat("Aaaa bbbb cccc. ", limit/16+10)

	for model, want := range map[string]int{"": 1, "original": 1, "a-later-model": 1, "textdetox": 2} {
		*bodies = nil
		results, err := client.AnalyzeSegments(ctx, text, Model(model))
		if err != nil || len(results) != want || len(*bodies) != want {
			t.Errorf("model %q: %d results from %d requests, error %v; want %d",
				model, len(results), len(*bodies), err, want)
		}
		joined := ""
		for _, raw := range *bodies {
			var body struct {
				Text  string `json:"text"`
				Model string `json:"model"`
			}
			json.Unmarshal([]byte(raw), &body)
			if body.Model != model || len(utf16.Encode([]rune(body.Text))) > MaxTextLengthOf(model) {
				t.Errorf("model %q: a segment of %d for the model %q", model, len(body.Text), body.Model)
			}
			joined += body.Text
		}
		if joined != text {
			t.Errorf("model %q: the segments joined are not the text", model)
		}
	}
}

func TestAnalyzeTakesTheHighestOfASeventhScoreFromAModelThatHasOne(t *testing.T) {
	seven := func(sexualExplicit string) string {
		return `{"model":"unbiased","scores":{"toxicity":0.1,"severe_toxicity":0.1,"obscene":0.1,` +
			`"threat":0.1,"insult":0.1,"identity_attack":0.1,"sexual_explicit":` + sexualExplicit + `}}`
	}
	answers := []string{seven("0.2"), seven("0.7")}
	sent := 0
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, answers[sent])
		sent++
	}))
	t.Cleanup(s.Close)
	// Longer than the model takes at once, so it is sent as two segments.
	text := strings.Repeat("a", 1_500) + " " + strings.Repeat("b", 1_500)

	result, err := New(WithBaseURL(s.URL), WithAPIKey(""), WithCache(nil), WithModel("unbiased")).
		Analyze(context.Background(), text)
	if err != nil || sent != 2 {
		t.Fatalf("%d requests, error %v", sent, err)
	}
	if got := result.Scores.SexualExplicit; got == nil || *got != 0.7 {
		raw, _ := json.Marshal(result)
		t.Errorf("%s, want sexual_explicit 0.7", raw)
	}
}

func TestAnalyzeTakesTheHighestOfTheScoresTheFirstSegmentHas(t *testing.T) {
	answers := []string{
		`{"model":"first","scores":{"toxicity":0.2,"insult":0.5,"threat":0.6}}`,
		`{"model":"second","scores":{"toxicity":0.9,"insult":0.1,"obscene":0.8}}`,
		`{"model":"third","scores":{"toxicity":0.3,"insult":0.7}}`,
	}
	sent := 0
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, answers[sent])
		sent++
	}))
	t.Cleanup(s.Close)
	text := strings.Repeat("Aaaa bbbb cccc. ", 200)

	result, err := New(WithBaseURL(s.URL), WithAPIKey(""), WithModel("textdetox")).
		Analyze(context.Background(), text)
	if err != nil || sent != 3 {
		t.Fatalf("%d requests, error %v", sent, err)
	}
	// Threat is only the first segment's, and obscene, which the first has not, stays nil.
	insult, threat := 0.7, 0.6
	want := AnalyzeResult{Model: "first", Scores: Scores{Toxicity: 0.9, Insult: &insult, Threat: &threat}}
	if !reflect.DeepEqual(*result, want) {
		raw, _ := json.Marshal(result)
		t.Errorf("%s, want toxicity 0.9, insult 0.7, threat 0.6 from the model first", raw)
	}
}
