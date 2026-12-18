// Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's kind and
// code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the client.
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

	result, err := detoxify.New(options...).Analyze(context.Background(), text)

	var line any
	var failure *detoxify.Error
	switch {
	case err == nil:
		line = map[string]any{"ok": true, "model": result.Model, "scores": result.Scores}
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

func orNull(present bool, value any) any {
	if !present {
		return nil
	}
	return value
}
