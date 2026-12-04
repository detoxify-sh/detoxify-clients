#!/bin/sh
# Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's kind and
# code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the command.
#
#   sh examples/analyze.sh

here=$(dirname "$0")
output=$(sh "$here/../detoxify.sh" --json --no-cache -- "${DETOXIFY_TEXT-hello}" 2>&1)
status=$?

if [ "$status" -eq 0 ]; then
  printf '{"ok":true,%s\n' "${output#\{}"
elif [ "$status" -ge 10 ]; then
  # The exit status is the kind; the error it printed names it too, as the other clients'
  # classes are named.
  kind=$(printf '%s\n' "$output" | sed -n 's/.*"kind":"\([^"]*\)".*/\1/p')
  code=$(printf '%s\n' "$output" | sed -n 's/.*"code":\([^,]*\),"status".*/\1/p')
  http=$(printf '%s\n' "$output" | sed -n 's/.*"status":\([^,]*\),"message".*/\1/p')
  printf '{"ok":false,"class":"%sError","code":%s,"status":%s}\n' "$kind" "$code" "$http"
else
  printf '%s\n' "$output" >&2
  exit 1
fi
