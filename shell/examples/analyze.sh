#!/bin/sh
# Analyzes DETOXIFY_TEXT and prints one line of JSON: the scores, or the error's kind and
# code. DETOXIFY_API_KEY and DETOXIFY_BASE_URL configure the command. With
# DETOXIFY_EXAMPLE_ENVIRONMENT set, the text is submitted to that environment and its
# result waited for.
#
#   sh examples/analyze.sh

here=$(dirname "$0")
if [ -n "${DETOXIFY_EXAMPLE_ENVIRONMENT-}" ]; then
  # The text is handed over to be scored later (which needs a paid plan) and its result
  # waited for, in place of a call that waits.
  output=$(sh "$here/../detoxify.sh" --json --environment "$DETOXIFY_EXAMPLE_ENVIRONMENT" \
    --wait -- "${DETOXIFY_TEXT-hello}" 2>&1)
else
  output=$(sh "$here/../detoxify.sh" --json --no-cache -- "${DETOXIFY_TEXT-hello}" 2>&1)
fi
status=$?

if [ "$status" -eq 0 ] && [ -n "${DETOXIFY_EXAMPLE_ENVIRONMENT-}" ]; then
  # {"id":"…","status":"completed","result":{"model":…,"scores":{…}}}, or failed with why.
  case $output in
    *'"status":"completed"'*)
      printf '%s\n' "$output" |
        sed 's/^{"id":\("[^"]*"\),"status":"completed","result":{\(.*\)}}$/{"ok":true,"id":\1,\2}/'
      ;;
    *)
      id=$(printf '%s\n' "$output" | sed -n 's/^{"id":\("[^"]*"\),.*/\1/p')
      code=$(printf '%s\n' "$output" | sed -n 's/.*"error":{"code":\("[^"]*"\),.*/\1/p')
      printf '{"ok":false,"id":%s,"class":"DetoxifyError","code":%s,"status":null}\n' "$id" "$code"
      ;;
  esac
elif [ "$status" -eq 0 ]; then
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
