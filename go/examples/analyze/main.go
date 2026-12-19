// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's kind and
// code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client. With
// DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to be scored later (which needs a
// paid plan) and the result waited for, in place of a call that waits.
//
//	go run ./examples/analyze
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"

	detoxify "detoxify.sh/go/v2"
)

func main() {
	var options []detoxify.Option
	if baseURL := os.Getenv("DETOXIFY_BASE_URL"); baseURL != "" {
		options = append(options, detoxify.WithBaseURL(baseURL))
	}
	text, given := os.LookupEnv("DETOXIFY_TEXT")
	if !given {
		text = "hello"
	}

	client := detoxify.New(options...)
	ctx := context.Background()

	var line any
	var err error
	if environment := os.Getenv("DETOXIFY_EXAMPLE_ENVIRONMENT"); environment != "" {
		line, err = later(ctx, client, text, environment)
	} else {
		var result *detoxify.AnalyzeResult
		if result, err = client.Analyze(ctx, text); err == nil {
			line = map[string]any{"ok": true, "model": result.Model, "scores": result.Scores}
		}
	}

	var failure *detoxify.Error
	switch {
	case err == nil:
	case errors.As(err, &failure):
		line = map[string]any{
			"ok": false,
			// The kind's type name, as the other clients print their class's: "Error" for a
			// code this client has no kind for.
			"class":  strings.TrimPrefix(fmt.Sprintf("%T", err), "*detoxify."),
			"code":   orNull(failure.Code != "", failure.Code),
			"status": orNull(failure.Status != 0, failure.Status),
		}
	default:
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	encoded, _ := json.Marshal(line)
	fmt.Println(string(encoded))
}

// later submits the text and waits for its result: the line for one that was scored, or for
// one that could not be.
func later(ctx context.Context, client *detoxify.Client, text, environment string) (any, error) {
	submission, err := client.Submit(ctx, text, environment)
	if err != nil {
		return nil, err
	}
	result, err := client.WaitForResult(ctx, submission.ID)
	if err != nil {
		return nil, err
	}
	if result.Status == detoxify.StatusCompleted {
		return map[string]any{
			"ok": true, "id": submission.ID,
			"model": result.Result.Model, "scores": result.Result.Scores,
		}, nil
	}
	return map[string]any{
		"ok": false, "id": submission.ID, "class": "Error", "code": result.Error.Code, "status": nil,
	}, nil
}

func orNull(present bool, value any) any {
	if !present {
		return nil
	}
	return value
}
