#!/bin/sh
# detoxify.sh: score a text's toxicity from the command line.
#
# A POSIX shell client for the detoxify.sh API. It needs curl and the standard utilities
# (awk, sed, od, tail, head, tr, date, mktemp), and runs on macOS, Linux and Windows
# (Git Bash, MSYS2 or WSL). Run `detoxify.sh --help` for how to use it.
#
# Nothing here is specific to bash: it is tested under sh, dash and bash.

set -u

VERSION="2.0.0"
PROGRAM="detoxify.sh"

DEFAULT_BASE_URL="https://api.detoxify.sh"
# The longest text the API takes in one request, in UTF-16 code units, when no model is named.
MAX_TEXT_LENGTH=12000
# The longest text each model takes. A model that costs more to run takes less at once.
MAX_TEXT_LENGTHS="original=12000 unbiased=2000 multilingual=12000 textdetox=1500 granite=12000"
# No wait between tries is longer than this, whatever Retry-After says.
MAX_RETRY_AFTER=60
CACHE_MAX_AGE=21600

# Text is handled as bytes everywhere. Without this, sed and awk on macOS refuse bytes that
# are not valid UTF-8, and each awk would count characters its own way.
LC_ALL=C
export LC_ALL

usage() {
  cat <<EOF
$PROGRAM $VERSION: score a text's toxicity.

Usage:
  $PROGRAM [options] "some text"
  $PROGRAM [options] -f comment.txt
  some-command | $PROGRAM [options]
  $PROGRAM [options] --create-publishable-key [--expires-in SECS] ...

Prints the scores as JSON:
  {"model":"original","scores":{"toxicity":0.0007,"severe_toxicity":0.0001,...}}
Which scores there are depends on the model: another than the default may have
only toxicity, or a seventh, sexual_explicit.

Options (each one overrides its environment variable):
  -k, --api-key KEY     Your API key. Empty means no key.        DETOXIFY_API_KEY
      --mode MODE       server, or client: on a device you do    DETOXIFY_MODE
                        not control, where an API key must never
                        be. Unsaid, it is client when a
                        publishable key or a command that prints
                        one is given, and server otherwise.
      --publishable-key KEY                                      DETOXIFY_PUBLISHABLE_KEY
                        Client mode: the publishable key your
                        server minted (dtxp_...).
      --publishable-key-command COMMAND                          DETOXIFY_PUBLISHABLE_KEY_COMMAND
                        Client mode: a command that prints a
                        publishable key. It is run when a key is
                        first needed, and again when the key has
                        expired.
  -m, --model NAME      The model to score with, such as         DETOXIFY_MODEL
                        textdetox. Empty, or unsaid, is the
                        API's default model.
  -u, --base-url URL    The API's address.                       DETOXIFY_BASE_URL
      --json            Print JSON (the default).                DETOXIFY_FORMAT=json
      --table           Print a table for reading.               DETOXIFY_FORMAT=table
  -t, --threshold N     Exit with status 1 when any score is     DETOXIFY_THRESHOLD
                        N or higher (N from 0 to 1).
  -q, --quiet           Print nothing on success.
  -f, --file FILE       Read the text from FILE (- is standard input).
  -s, --segments        Print one result for each part a long text was sent in.
      --no-split        Send a long text whole, for the API      DETOXIFY_SPLIT=0
                        to refuse. (--split turns it back on.)
      --timeout SECS    How long one try may take (30).          DETOXIFY_TIMEOUT
      --retries N       Tries after the first (2).               DETOXIFY_MAX_RETRIES
      --no-cache        Do not keep or reuse results.            DETOXIFY_CACHE=0
                        (--cache turns it back on.)
      --cache-dir DIR   Where results are kept.                  DETOXIFY_CACHE_DIR
      --cache-size N    How many results are kept (1000).        DETOXIFY_CACHE_SIZE
      --clear-cache     Delete the kept results and exit.
  -h, --help            Show this help.
  -V, --version         Show the version.

Minting a publishable key (server mode, with your API key):
      --create-publishable-key
                        Mint a key for a browser or device to call the API
                        with, print it as JSON (--table: for reading), and exit.
      --expires-in SECS       How long it lasts (the API's default is an hour).
      --allowed-origin ORIGIN Only pages of this origin may use it. Repeat
                              the option for several.
      --device-key THUMBPRINT Only the device holding this key may use it.
      --max-units N           The most it may use.
      --label TEXT            Shown beside its usage. No personal data.

Examples:
  export DETOXIFY_API_KEY=dtx_...
  $PROGRAM "You are a wonderful person"
  $PROGRAM --table -f comment.txt
  if ! $PROGRAM -q -t 0.8 "\$comment"; then echo "Hold it for review"; fi
  $PROGRAM --create-publishable-key --expires-in 600 --max-units 200
  $PROGRAM --publishable-key-command "curl -fsS https://app.example.com/detoxify-key" "\$comment"

Exit status:
  0 scored    1 at or above --threshold    2 used wrongly
  10 other API error     11 invalid request    12 authentication
  13 quota exceeded      14 account suspended  15 rate limit
  16 service unavailable 17 network            18 permission denied
  19 the publishable key command failed
EOF
}

# A mistake in how the command was used. Always plain text, whatever the format.
misuse() {
  printf '%s: %s\n' "$PROGRAM" "$1" >&2
  printf 'Try: %s --help\n' "$PROGRAM" >&2
  exit 2
}

# --- errors --------------------------------------------------------------------------------

# What went wrong on the last try: e_kind, e_exit, e_code, e_status, e_message and the rest.
# The exit status tells the kinds apart, as an error class does in the other clients.
kind_of_code() {
  case $1 in
    invalid_request | payload_too_large) e_kind=InvalidRequest e_exit=11 ;;
    unauthorized | publishable_key_expired) e_kind=Authentication e_exit=12 ;;
    key_not_allowed | model_not_allowed) e_kind=PermissionDenied e_exit=18 ;;
    quota_exceeded | anonymous_quota_exceeded | publishable_key_exhausted)
      e_kind=QuotaExceeded e_exit=13
      ;;
    account_suspended) e_kind=AccountSuspended e_exit=14 ;;
    rate_limited) e_kind=RateLimit e_exit=15 ;;
    internal_error | analysis_failed | overloaded | auth_unavailable | metering_unavailable | analysis_timeout)
      e_kind=ServiceUnavailable e_exit=16
      ;;
    *) e_kind=Detoxify e_exit=10 ;;
  esac
}

no_error() {
  e_kind="" e_exit="" e_code="" e_code_json="" e_status="" e_message="" e_message_json=""
  e_help="" e_help_json="" e_retry_after="" e_details="" e_details_json=""
}

fail() {
  if [ "$format" = json ]; then
    printf '{"error":{"kind":"%s","code":%s,"status":%s,"message":%s,"help_url":%s,"retry_after":%s,"details":%s}}\n' \
      "$e_kind" "${e_code_json:-null}" "${e_status:-null}" "$e_message_json" \
      "${e_help_json:-null}" "${e_retry_after:-null}" "${e_details_json:-null}" >&2
  else
    if [ -n "$e_code" ] && [ -n "$e_status" ]; then
      printf '%s: %s (%s, HTTP %s)\n' "$PROGRAM" "$e_message" "$e_code" "$e_status" >&2
    elif [ -n "$e_code" ]; then
      printf '%s: %s (%s)\n' "$PROGRAM" "$e_message" "$e_code" >&2
    else
      printf '%s: %s\n' "$PROGRAM" "$e_message" >&2
    fi
    if [ -n "$e_details" ]; then
      printf '%s\n' "$e_details" | sed 's/^/  /' >&2
    fi
    [ -z "$e_help" ] || printf '  More at %s\n' "$e_help" >&2
    [ -z "$e_retry_after" ] || printf '  Try again in %s seconds.\n' "$e_retry_after" >&2
  fi
  exit "$e_exit"
}

# refuse MESSAGE: the settings contradict each other in a way that could expose an API key
# or send the wrong kind of key. Unlike a misuse it is reported as an error of code
# invalid_configuration, as the other clients report it, and before anything is sent. The
# message is written into JSON as it is, so it holds no quote or backslash, and never a key.
refuse() {
  no_error
  e_kind=Detoxify e_exit=10 e_code=invalid_configuration e_code_json='"invalid_configuration"'
  e_message=$1 e_message_json="\"$1\""
  fail
}

# --- options ---------------------------------------------------------------------------

text=""
have_text=""
from_file=""
quiet=""
segments=""
clear_cache=""
create_key=""
# The origins a new publishable key is locked to, one on each line.
origins=""
have_origins=""

# need NAME COUNT INLINE: an option's value must follow it.
need() {
  [ "$2" -ge 2 ] || misuse "$1 needs a value"
}
# flag NAME INLINE: an option that takes no value was not given one with "=".
flag() {
  [ -z "$2" ] || misuse "$1 takes no value"
}

inline=""
options=1
while [ $# -gt 0 ]; do
  if [ -z "$options" ]; then
    text="${text}${have_text:+ }$1"
    have_text=1
    shift
    continue
  fi
  case $1 in
    --)
      options=""
      shift
      continue
      ;;
    --*=*)
      # --name=value is --name value.
      name=${1%%=*}
      value=${1#*=}
      shift
      set -- "$name" "$value" "$@"
      inline=1
      continue
      ;;
  esac
  case $1 in
    -k | --api-key) need "$1" $# && o_api_key=$2 && shift ;;
    -m | --model) need "$1" $# && o_model=$2 && shift ;;
    -u | --base-url) need "$1" $# && o_base_url=$2 && shift ;;
    -t | --threshold) need "$1" $# && o_threshold=$2 && shift ;;
    -f | --file) need "$1" $# && from_file=$2 && shift ;;
    --format) need "$1" $# && o_format=$2 && shift ;;
    --timeout) need "$1" $# && o_timeout=$2 && shift ;;
    --retries) need "$1" $# && o_retries=$2 && shift ;;
    --cache-dir) need "$1" $# && o_cache_dir=$2 && shift ;;
    --cache-size) need "$1" $# && o_cache_size=$2 && shift ;;
    --mode) need "$1" $# && o_mode=$2 && shift ;;
    --publishable-key) need "$1" $# && o_publishable_key=$2 && shift ;;
    --publishable-key-command) need "$1" $# && o_key_command=$2 && shift ;;
    --expires-in) need "$1" $# && o_expires_in=$2 && shift ;;
    --max-units) need "$1" $# && o_max_units=$2 && shift ;;
    --device-key) need "$1" $# && o_device_key=$2 && shift ;;
    --label) need "$1" $# && o_label=$2 && shift ;;
    --allowed-origin)
      need "$1" $#
      case $2 in
        *"
"*) misuse "--allowed-origin: an origin cannot contain a line break" ;;
      esac
      origins="${origins}${have_origins:+
}$2"
      have_origins=1
      shift
      ;;
    --create-publishable-key) flag "$1" "$inline" && create_key=1 ;;
    --json) flag "$1" "$inline" && o_format=json ;;
    --table) flag "$1" "$inline" && o_format=table ;;
    -q | --quiet) flag "$1" "$inline" && quiet=1 ;;
    -s | --segments) flag "$1" "$inline" && segments=1 ;;
    --split) flag "$1" "$inline" && o_split=1 ;;
    --no-split) flag "$1" "$inline" && o_split=0 ;;
    --cache) flag "$1" "$inline" && o_cache=1 ;;
    --no-cache) flag "$1" "$inline" && o_cache=0 ;;
    --clear-cache) flag "$1" "$inline" && clear_cache=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    -V | --version)
      printf '%s %s\n' "$PROGRAM" "$VERSION"
      exit 0
      ;;
    -)
      from_file=-
      ;;
    -?*)
      misuse "unknown option $1 (put -- before a text that starts with a dash)"
      ;;
    *)
      text="${text}${have_text:+ }$1"
      have_text=1
      ;;
  esac
  inline=""
  shift
done

# --- settings: the option, else the environment variable, else the default ---------------

# Each setting remembers where its value came from, so a bad one can be named.
# pick OPTION-NAME OPTION-VALUE-OR-UNSET ENV-NAME ENV-VALUE DEFAULT: sets $picked and $source.
pick() {
  if [ "$2" != "$UNSET" ]; then
    picked=$2
    source=$1
  elif [ -n "$4" ]; then
    picked=$4
    source=$3
  else
    picked=$5
    source=""
  fi
}
# A value no option can hold, standing for "not given".
UNSET="$(printf '\001unset')"

# on_or_off: reads $picked as a switch.
on_or_off() {
  case $picked in
    1 | true | yes | on) picked=1 ;;
    0 | false | no | off) picked=0 ;;
    *) misuse "$source: expected 1 or 0, got '$picked'" ;;
  esac
}
whole_number() {
  case $picked in
    '' | *[!0-9]*) misuse "$source: expected a whole number, got '$picked'" ;;
  esac
}
decimal() {
  case $picked in
    '' | . | *[!0-9.]* | *.*.*) misuse "$source: expected a number, got '$picked'" ;;
  esac
}

pick --publishable-key "${o_publishable_key-$UNSET}" \
  DETOXIFY_PUBLISHABLE_KEY "${DETOXIFY_PUBLISHABLE_KEY-}" ""
publishable_key=$picked
publishable_key_source=$source
pick --publishable-key-command "${o_key_command-$UNSET}" \
  DETOXIFY_PUBLISHABLE_KEY_COMMAND "${DETOXIFY_PUBLISHABLE_KEY_COMMAND-}" ""
key_command=$picked
if [ -n "$publishable_key" ] && [ -n "$key_command" ]; then
  # An option overrides a variable, the other setting's variable too.
  case "$publishable_key_source $source" in
    "--publishable-key DETOXIFY_PUBLISHABLE_KEY_COMMAND") key_command="" ;;
    "DETOXIFY_PUBLISHABLE_KEY --publishable-key-command") publishable_key="" ;;
    *) misuse "give a publishable key or a command that prints one, not both" ;;
  esac
fi

pick --mode "${o_mode-$UNSET}" DETOXIFY_MODE "${DETOXIFY_MODE-}" ""
mode=$picked
if [ -z "$source" ]; then
  # Unsaid, the mode is what the keys say: a publishable key, or a command that prints one,
  # is only ever given to a device.
  if [ -n "$publishable_key$key_command" ]; then mode=client; else mode=server; fi
fi
case $mode in
  server | client) ;;
  *) misuse "$source: expected server or client, got '$mode'" ;;
esac

if [ -n "${o_api_key+set}" ]; then
  api_key=$o_api_key
elif [ "$mode" = client ]; then
  # Client mode never reads the variable: on a device it could only be there by mistake,
  # and using it would send a server's key from a place it must not be.
  api_key=""
else
  api_key=${DETOXIFY_API_KEY-}
fi

# A model's name is sent as given, known here or not. An empty --model names none, whatever
# the variable says.
pick --model "${o_model-$UNSET}" DETOXIFY_MODEL "${DETOXIFY_MODEL-}" ""
model=$picked
case $model in
  *"
"* | *"$(printf '\r')"*) misuse "$source: a model's name cannot contain a line break" ;;
esac
# Where a text for the model is split: its own limit, or the default's for one unknown here.
text_limit=$MAX_TEXT_LENGTH
for known in $MAX_TEXT_LENGTHS; do
  [ "${known%%=*}" != "$model" ] || text_limit=${known#*=}
done

pick --base-url "${o_base_url-$UNSET}" DETOXIFY_BASE_URL "${DETOXIFY_BASE_URL-}" "$DEFAULT_BASE_URL"
base_url=$picked
while :; do
  case $base_url in
    */) base_url=${base_url%/} ;;
    *) break ;;
  esac
done
case $base_url in
  http://?* | https://?*) ;;
  *) misuse "${source:---base-url}: expected an address starting with https://, got '$base_url'" ;;
esac

pick --format "${o_format-$UNSET}" DETOXIFY_FORMAT "${DETOXIFY_FORMAT-}" json
format=$picked
case $format in
  json | table) ;;
  *) misuse "$source: expected json or table, got '$format'" ;;
esac

pick --threshold "${o_threshold-$UNSET}" DETOXIFY_THRESHOLD "${DETOXIFY_THRESHOLD-}" ""
threshold=$picked
if [ -n "$source" ]; then
  decimal
  awk -v n="$threshold" 'BEGIN { exit !(n >= 0 && n <= 1) }' ||
    misuse "$source: expected a number from 0 to 1, got '$threshold'"
fi

pick --timeout "${o_timeout-$UNSET}" DETOXIFY_TIMEOUT "${DETOXIFY_TIMEOUT-}" 30
timeout=$picked
decimal
awk -v n="$timeout" 'BEGIN { exit !(n > 0) }' ||
  misuse "$source: expected seconds above 0, got '$timeout'"

pick --retries "${o_retries-$UNSET}" DETOXIFY_MAX_RETRIES "${DETOXIFY_MAX_RETRIES-}" 2
max_retries=$picked
whole_number

pick --split "${o_split-$UNSET}" DETOXIFY_SPLIT "${DETOXIFY_SPLIT-}" 1
on_or_off
split=$picked

pick --cache "${o_cache-$UNSET}" DETOXIFY_CACHE "${DETOXIFY_CACHE-}" 1
on_or_off
cache=$picked

pick --cache-size "${o_cache_size-$UNSET}" DETOXIFY_CACHE_SIZE "${DETOXIFY_CACHE_SIZE-}" 1000
cache_size=$picked
whole_number
[ "$cache_size" -gt 0 ] || cache=0

if [ -n "${XDG_CACHE_HOME-}" ]; then
  default_cache_dir=$XDG_CACHE_HOME/$PROGRAM
elif [ -n "${HOME-}" ]; then
  default_cache_dir=$HOME/.cache/$PROGRAM
else
  default_cache_dir=""
fi
pick --cache-dir "${o_cache_dir-$UNSET}" DETOXIFY_CACHE_DIR "${DETOXIFY_CACHE_DIR-}" "$default_cache_dir"
cache_dir=$picked
[ -n "$cache_dir" ] || cache=0

# Entries are named by 64 hexadecimal digits, after "v3-" for a result of a model that was
# named, and nothing else in the directory is touched. "v2-" was that prefix while a result
# had at most six scores: such an entry is never read, since it may lack a seventh score its
# model has, but it is still counted and cleared here, or it would stay for good.
cache_entries() {
  ls -t "$cache_dir" 2>/dev/null |
    awk '{ name = $0; sub(/^v[23]-/, "", name) } length(name) == 64 && name !~ /[^0-9a-f]/'
}

if [ -n "$clear_cache" ]; then
  if [ -n "$cache_dir" ] && [ -d "$cache_dir" ]; then
    cache_entries | while IFS= read -r entry; do
      rm -f "$cache_dir/$entry"
    done
  fi
  exit 0
fi

case $api_key in
  *"
"* | *"$(printf '\r')"*) misuse "the API key cannot contain a line break" ;;
esac
case $publishable_key in
  *"
"* | *"$(printf '\r')"*) misuse "the publishable key cannot contain a line break" ;;
esac

if [ -n "$create_key" ]; then
  [ -z "$have_text" ] && [ -z "$from_file" ] || misuse "--create-publishable-key takes no text"
  # Each goes into the request as a JSON number, which cannot start with a spare zero.
  for source in --expires-in --max-units; do
    if [ "$source" = --expires-in ]; then picked=${o_expires_in-1}; else picked=${o_max_units-1}; fi
    whole_number
    case $picked in
      0?*) misuse "$source: expected a whole number, got '$picked'" ;;
    esac
  done
elif [ -n "${o_expires_in+set}${o_max_units+set}${o_device_key+set}${o_label+set}$have_origins" ]; then
  misuse "--expires-in, --allowed-origin, --device-key, --max-units and --label go with --create-publishable-key"
fi

# The two kinds of key are never mixed: each of these would put an API key where anyone
# could read it, or send a key the API cannot take.
if [ "$mode" = client ]; then
  [ -z "$api_key" ] ||
    refuse "An API key must not be used in client mode: anyone using the device could read it. Mint a publishable key on your server (--create-publishable-key) and pass it with --publishable-key."
  case $publishable_key in
    dtx_*) refuse "That is an API key, not a publishable key. An API key must never reach a browser or device: have your server mint a publishable key (--create-publishable-key) and send that." ;;
  esac
  [ -z "$create_key" ] ||
    refuse "Client mode cannot mint publishable keys: do it on your server."
else
  case $api_key in
    dtxp_*) refuse "A publishable key is for client mode: pass it with --publishable-key." ;;
  esac
  [ -z "$publishable_key$key_command" ] ||
    refuse "A publishable key, or a command that prints one, is for client mode: leave --mode out, or set --mode client."
  [ -z "$create_key" ] || [ -n "$api_key" ] ||
    refuse "Minting a publishable key needs your API key."
fi

command -v curl >/dev/null 2>&1 || misuse "curl is needed and was not found"

# --- a private place to work ---------------------------------------------------------------

# Everything sent and received passes through files here, readable by this user only and
# removed on the way out. The key is among them: it reaches curl in a file, never as an
# argument other users could read from the process list.
umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/detoxify.XXXXXX") || misuse "could not make a temporary directory"
# shellcheck disable=SC2064
trap "rm -rf '$work'" EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# --- the text ------------------------------------------------------------------------------

# A NUL cannot travel through the shell or JSON-encode usefully, so it is dropped.
if [ -n "$create_key" ]; then
  : >"$work/text"
elif [ -n "$from_file" ]; then
  [ -z "$have_text" ] || misuse "give the text as arguments or with --file, not both"
  if [ "$from_file" = - ]; then
    tr -d '\000' >"$work/text"
  else
    [ -f "$from_file" ] && [ -r "$from_file" ] || misuse "cannot read $from_file"
    tr -d '\000' <"$from_file" >"$work/text"
  fi
elif [ -n "$have_text" ]; then
  printf '%s' "$text" >"$work/text"
elif [ -t 0 ]; then
  misuse "no text given"
else
  tr -d '\000' >"$work/text"
fi

# --- awk programs --------------------------------------------------------------------------
# Kept in variables so the script stays one file. None may contain a single quote.

# Where to cut a long text. Reads the text as decimal bytes (od) and prints "offset length"
# for each segment, in bytes. The rules are the ones every client shares: within the first
# `limit` UTF-16 code units, cut after the last sentence end that is followed by whitespace,
# else after the last whitespace, else at the limit without parting a character.
AWK_SEGMENTS='
function is_space(c) { return c == 32 || c == 9 || c == 10 || c == 13 }
function continues(i) { return i <= n && b[i] >= 128 && b[i] < 192 }
# How many bytes the first segment from `start` takes, or 0 if the rest fits.
function cut_of(start,   at, units, c, size, width, sentence, space, last) {
  at = start; units = 0; sentence = 0; space = 0
  while (at <= n) {
    c = b[at]; size = 1; width = 1
    # A byte that is not the start of a valid character counts as one unit on its own.
    if (c >= 240 && c < 248 && continues(at + 1) && continues(at + 2) && continues(at + 3)) {
      size = 4; width = 2
    } else if (c >= 224 && c < 240 && continues(at + 1) && continues(at + 2)) size = 3
    else if (c >= 192 && c < 224 && continues(at + 1)) size = 2
    if (units + width > limit) break
    at += size; units += width
    last = b[at - 1]
    if (last == 46 || last == 33 || last == 63) {
      if (at <= n && is_space(b[at])) sentence = at
    } else if (is_space(last)) space = at
  }
  if (at > n) return 0
  if (sentence) return sentence - start
  if (space) return space - start
  return at - start
}
function blank(start, len,   i) {
  for (i = start; i < start + len; i++) if (!is_space(b[i])) return 0
  return 1
}
{ for (i = 1; i <= NF; i++) b[++n] = $i + 0 }
END {
  start = 1; count = 0
  while ((cut = cut_of(start)) > 0) {
    from[++count] = start; size_of[count] = cut; start += cut
  }
  from[++count] = start; size_of[count] = n - start + 1
  kept = 0
  if (count > 1) {
    for (i = 1; i <= count; i++) {
      if (!blank(from[i], size_of[i])) { print from[i] - 1, size_of[i]; kept++ }
    }
  }
  # One segment, or nothing but whitespace: the text goes whole.
  if (!kept) print 0, n
}'

# A text as a JSON string. Backslashes and quotes were escaped by sed before this; here the
# lines are joined with \n and control characters escaped. The input ends with a marker
# character and a newline, so that whether the text itself ended with a newline survives
# awk reading it as lines.
AWK_STRING='
BEGIN {
  ORS = ""
  for (i = 1; i < 32; i++) escape[sprintf("%c", i)] = sprintf("\\u%04x", i)
  escape["\t"] = "\\t"; escape["\r"] = "\\r"; escape["\b"] = "\\b"; escape["\f"] = "\\f"
  print "\""
}
function emit(line,   i, c, out) {
  if (line !~ /[\001-\037]/) { print line; return }
  out = ""
  for (i = 1; i <= length(line); i++) {
    c = substr(line, i, 1)
    out = out ((c in escape) ? escape[c] : c)
  }
  print out
}
NR > 1 { emit(previous); print "\\n" }
{ previous = $0 }
END { emit(substr(previous, 1, length(previous) - 1)); print "\"" }'

# Reads a response body (JSON) given its HTTP status, and prints what it holds as
# name=value lines: a result (with mint set, a new publishable key), the API error, or
# "unexpected" for anything else. Values that go back out as JSON are kept as the JSON they
# arrived as (the _json names); the plain ones are decoded for people.
AWK_READ='
function skip_space(   c) {
  while (pos <= n) {
    c = substr(s, pos, 1)
    if (c == " " || c == "\t" || c == "\n" || c == "\r") pos++
    else break
  }
}
function read_string(   start, c) {
  start = pos++
  while (pos <= n) {
    c = substr(s, pos, 1)
    if (c == "\\") pos += 2
    else if (c == "\"") { pos++; return substr(s, start, pos - start) }
    else if (c < " ") break
    else pos++
  }
  bad = 1
  return ""
}
# Reads one value at pos, records its type and compact JSON under path, and returns the JSON.
function read_value(path,   c, raw, key, item, count, rest) {
  skip_space()
  c = substr(s, pos, 1)
  if (c == "\"") {
    raw = read_string(); kind_of[path] = "string"
  } else if (c == "{") {
    pos++; raw = "{"; count = 0
    skip_space()
    if (substr(s, pos, 1) == "}") pos++
    else while (!bad) {
      skip_space()
      if (substr(s, pos, 1) != "\"") { bad = 1; break }
      key = read_string()
      skip_space()
      if (substr(s, pos, 1) != ":") { bad = 1; break }
      pos++
      item = read_value(path "." substr(key, 2, length(key) - 2))
      raw = raw (count++ ? "," : "") key ":" item
      skip_space()
      c = substr(s, pos, 1); pos++
      if (c == "}") break
      if (c != ",") bad = 1
    }
    raw = raw "}"; kind_of[path] = "object"
  } else if (c == "[") {
    pos++; raw = "["; count = 0
    skip_space()
    if (substr(s, pos, 1) == "]") pos++
    else while (!bad) {
      item = read_value(path "." count)
      raw = raw (count++ ? "," : "") item
      skip_space()
      c = substr(s, pos, 1); pos++
      if (c == "]") break
      if (c != ",") bad = 1
    }
    raw = raw "]"; kind_of[path] = "array"; length_of[path] = count
  } else {
    rest = substr(s, pos, 40)
    if (match(rest, /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) {
      raw = substr(rest, 1, RLENGTH); kind_of[path] = "number"
    } else if (rest ~ /^true/) { raw = "true"; kind_of[path] = "other" }
    else if (rest ~ /^false/) { raw = "false"; kind_of[path] = "other" }
    else if (rest ~ /^null/) { raw = "null"; kind_of[path] = "null" }
    else { bad = 1; return "" }
    pos += length(raw)
  }
  value_of[path] = raw
  return raw
}
function hex(digits,   i, v) {
  v = 0
  for (i = 1; i <= length(digits); i++)
    v = v * 16 + index("0123456789abcdef", tolower(substr(digits, i, 1))) - 1
  return v
}
function utf8(point) {
  if (point < 32) return " "
  if (point < 128) return sprintf("%c", point)
  if (point < 2048) return sprintf("%c%c", 192 + int(point / 64), 128 + point % 64)
  if (point < 65536)
    return sprintf("%c%c%c", 224 + int(point / 4096), 128 + int(point / 64) % 64, 128 + point % 64)
  return sprintf("%c%c%c%c", 240 + int(point / 262144), 128 + int(point / 4096) % 64, \
    128 + int(point / 64) % 64, 128 + point % 64)
}
# A JSON string as plain text on one line: line breaks and the like become spaces.
function plain(raw,   out, i, c, e, point, low) {
  out = ""
  raw = substr(raw, 2, length(raw) - 2)
  for (i = 1; i <= length(raw); i++) {
    c = substr(raw, i, 1)
    if (c != "\\") { out = out c; continue }
    e = substr(raw, ++i, 1)
    if (e == "u") {
      point = hex(substr(raw, i + 1, 4)); i += 4
      if (point >= 55296 && point < 56320 && substr(raw, i + 1, 2) == "\\u") {
        low = hex(substr(raw, i + 3, 4))
        if (low >= 56320 && low < 57344) {
          point = 65536 + (point - 55296) * 1024 + (low - 56320); i += 6
        }
      }
      out = out utf8(point)
    } else if (e == "n" || e == "r" || e == "t" || e == "b" || e == "f") out = out " "
    else out = out e
  }
  return out
}
# Any text as a JSON string.
function quoted(text,   out, i, c) {
  out = ""
  for (i = 1; i <= length(text); i++) {
    c = substr(text, i, 1)
    if (c == "\"" || c == "\\") out = out "\\" c
    else if (c < " ") out = out " "
    else out = out c
  }
  return "\"" out "\""
}
# A detail field as the string every client gives: itself, "" when missing, else its JSON.
function detail_field(path) {
  if (kind_of[path] == "string") return value_of[path]
  if (!(path in kind_of) || kind_of[path] == "null") return "\"\""
  return quoted(value_of[path])
}
function unexpected() {
  print "kind=unexpected"
  print "message=The API answered with an unexpected response (HTTP " status ")."
}
{ s = s (NR > 1 ? "\n" : "") $0 }
END {
  n = length(s); pos = 1; bad = 0
  read_value("")
  skip_space()
  if (pos <= n) bad = 1

  names = "toxicity severe_toxicity obscene threat insult identity_attack sexual_explicit"
  count = split(names, name, " ")

  if (status == 200 && mint) {
    if (bad || kind_of[".id"] != "string" || kind_of[".publishable_key"] != "string" \
      || kind_of[".expires_at"] != "string") { unexpected(); exit }
    # A lock the API did not set, or did not send as what it should be, is null.
    json = "null"; shown = "-"
    if (kind_of[".allowed_origins"] == "array") {
      json = ""; shown = ""; kept = 0
      for (i = 0; i < length_of[".allowed_origins"]; i++) {
        path = ".allowed_origins." i
        if (kind_of[path] != "string") continue
        json = json (kept ? "," : "") value_of[path]
        shown = shown (kept++ ? " " : "") plain(value_of[path])
      }
      json = "[" json "]"
    }
    device = (kind_of[".device_key"] == "string")
    units = (kind_of[".max_units"] == "number")
    label = (kind_of[".label"] == "string")
    print "kind=key"
    print "result={\"id\":" value_of[".id"] ",\"key\":" value_of[".publishable_key"] \
      ",\"expires_at\":" value_of[".expires_at"] ",\"allowed_origins\":" json \
      ",\"device_key\":" (device ? value_of[".device_key"] : "null") \
      ",\"max_units\":" (units ? value_of[".max_units"] : "null") \
      ",\"label\":" (label ? value_of[".label"] : "null") "}"
    printf "row=%-16s %s\n", "id", plain(value_of[".id"])
    printf "row=%-16s %s\n", "key", plain(value_of[".publishable_key"])
    printf "row=%-16s %s\n", "expires_at", plain(value_of[".expires_at"])
    printf "row=%-16s %s\n", "allowed_origins", shown
    printf "row=%-16s %s\n", "device_key", (device ? plain(value_of[".device_key"]) : "-")
    printf "row=%-16s %s\n", "max_units", (units ? value_of[".max_units"] : "-")
    printf "row=%-16s %s\n", "label", (label ? plain(value_of[".label"]) : "-")
    exit
  }

  if (status == 200) {
    if (bad || kind_of[".model"] != "string" || kind_of[".scores"] != "object") {
      unexpected(); exit
    }
    # The default model has its six scores. Any other must have toxicity. Either has
    # whichever of the rest it sent as numbers: one it has not is "-" among the scores.
    # The seventh, sexual_explicit, belongs to another model and is never required.
    original = (plain(value_of[".model"]) == "original")
    scores = ""; json = ""
    for (i = 1; i <= count; i++) {
      has = (kind_of[".scores." name[i]] == "number")
      if (!has && (i == 1 || (original && i <= 6))) { unexpected(); exit }
      scores = scores (i > 1 ? " " : "") (has ? value_of[".scores." name[i]] : "-")
      if (has) json = json (json == "" ? "" : ",") "\"" name[i] "\":" value_of[".scores." name[i]]
    }
    print "kind=result"
    print "model_json=" value_of[".model"]
    print "scores=" scores
    print "result={\"model\":" value_of[".model"] ",\"scores\":{" json "}}"
    exit
  }

  if (bad || kind_of[".error.code"] != "string" || kind_of[".error.message"] != "string") {
    unexpected(); exit
  }
  print "kind=error"
  print "code=" plain(value_of[".error.code"])
  print "code_json=" value_of[".error.code"]
  print "message=" plain(value_of[".error.message"])
  print "message_json=" value_of[".error.message"]
  if (kind_of[".error.help_url"] == "string") {
    print "help=" plain(value_of[".error.help_url"])
    print "help_json=" value_of[".error.help_url"]
  }
  if (kind_of[".error.details"] == "array") {
    json = ""; kept = 0
    for (i = 0; i < length_of[".error.details"]; i++) {
      path = ".error.details." i
      # A detail that is not an object is skipped: the code and message are what matter.
      if (kind_of[path] != "object") continue
      at = detail_field(path ".path"); what = detail_field(path ".message")
      json = json (kept++ ? "," : "") "{\"path\":" at ",\"message\":" what "}"
      print "detail=" plain(at) ": " plain(what)
    }
    print "details_json=[" json "]"
  }
}'

# The Retry-After of the last response in a file of headers, in whole seconds: the header
# holds either seconds or an HTTP date (in any of its three spellings). Prints nothing when
# there is none or it cannot be read.
AWK_RETRY_AFTER='
function days_before(year, month, day,   era, y, m) {
  # Days from 1 January 1970 to a date, by the usual civil-calendar arithmetic.
  y = year - (month <= 2); m = month + (month > 2 ? -3 : 9)
  era = int((y >= 0 ? y : y - 399) / 400)
  return era * 146097 + (y - era * 400) * 365 + int((y - era * 400) / 4) \
    - int((y - era * 400) / 100) + int((153 * m + 2) / 5) + day - 1 - 719468
}
tolower($0) ~ /^retry-after:/ {
  value = substr($0, index($0, ":") + 1)
  gsub(/^[ \t]+|[ \t\r]+$/, "", value)
}
/^HTTP\// { value = "" }
END {
  if (value == "") exit
  if (value ~ /^[0-9]+$/) {
    # Any wait is capped before it is used, so a huge value needs only to stay huge.
    print (length(value) > 9 ? 999999999 : value + 0)
    exit
  }
  count = split(value, part, /[ ,:-]+/)
  if (count < 7) exit
  if (part[2] ~ /^[0-9]+$/) {
    day = part[2]; word = part[3]; year = part[4]; hour = part[5]; minute = part[6]; second = part[7]
  } else {
    word = part[2]; day = part[3]; hour = part[4]; minute = part[5]; second = part[6]; year = part[7]
  }
  month = index("janfebmaraprmayjunjulaugsepoctnovdec", tolower(substr(word, 1, 3)))
  if (!month || (month - 1) % 3 || (day hour minute second year) !~ /^[0-9]+$/) exit
  month = (month + 2) / 3
  if (length(year) == 2) year += (year >= 69 ? 1900 : 2000)
  at = days_before(year + 0, month, day + 0) * 86400 + hour * 3600 + minute * 60 + second
  printf "%.0f\n", (at > now ? at - now : 0)
}'

# Each score the first segment has, as the highest among the segments that have it, keeping
# the number as the API wrote it. A score a model does not return is "-" throughout.
AWK_HIGHEST='
{
  for (i = 1; i <= 7; i++) {
    if (NR == 1) top[i] = $i
    else if (top[i] != "-" && $i != "-" && $i + 0 > top[i] + 0) top[i] = $i
  }
}
END { print top[1], top[2], top[3], top[4], top[5], top[6], top[7] }'

# A line of scores as the inside of a JSON object, with only the scores there are.
AWK_SCORES='
BEGIN { split("toxicity severe_toxicity obscene threat insult identity_attack sexual_explicit", name, " ") }
{
  json = ""
  for (i = 1; i <= 7; i++) if ($i != "-") json = json (json == "" ? "" : ",") "\"" name[i] "\":" $i
  print json
}'

AWK_TABLE='
BEGIN { split("toxicity severe_toxicity obscene threat insult identity_attack sexual_explicit", name, " ") }
{
  if (many) printf "%ssegment %d of %d\n", (NR > 1 ? "\n" : ""), NR, many
  for (i = 1; i <= 7; i++) if ($i != "-") printf "%-16s %s\n", name[i], $i
}'

# --- one request ---------------------------------------------------------------------------

curl_version=$(curl --version 2>/dev/null | sed -n '1s/^curl \([^ ]*\).*/\1/p')

# The key requests are sent with: the API key, or in client mode the publishable key, which
# a key command replaces as it goes.
if [ "$mode" = client ]; then
  credential=$publishable_key
else
  credential=$api_key
fi
# Which of the API's two routes is being called, and so how its answer is read.
endpoint=/v1/analyze
minting=""

# curl reads its headers from this file. In its quoted strings a backslash and a quote are
# escaped with a backslash.
write_config() {
  {
    printf 'user-agent = "detoxify-sh-shell/%s (curl/%s)"\n' "$VERSION" "${curl_version:-unknown}"
    printf 'header = "Accept: application/json"\n'
    printf 'header = "Content-Type: application/json"\n'
    # Without this curl waits a second for the server to agree to a body over a kilobyte.
    printf 'header = "Expect:"\n'
    if [ -n "$credential" ]; then
      printf 'header = "Authorization: Bearer %s"\n' \
        "$(printf '%s' "$credential" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
    fi
  } >"$work/config"
}
write_config

# json_string TEXT: prints the text as a JSON string.
json_string() {
  {
    printf '%s' "$1"
    printf 'X\n'
  } | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | awk "$AWK_STRING"
}

# fetch_key: runs the key command and makes what it prints the key to send. The command
# runs in a shell of its own with nothing on its standard input, and what it writes to
# standard error is shown only if it fails. Its failure ends the run with status 19, its
# own status and words in the message: it is the only one who knows what went wrong.
fetch_key() {
  credential=$(sh -c "$key_command" </dev/null 2>"$work/key-errors")
  command_status=$?
  if [ "$command_status" -ne 0 ]; then
    said=$(head -c 500 "$work/key-errors" | tr '\000-\037' ' ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//')
    no_error
    e_kind=KeyCommand e_exit=19
    e_message="The publishable key command failed with status $command_status${said:+: $said}"
    e_message_json=$(json_string "$e_message")
    fail
  fi
  # A Windows program ends its line with a carriage return as well.
  credential=$(printf '%s' "$credential" | tr -d '\r')
  case $credential in
    '' | *"
"*) refuse "The publishable key command must print one publishable key (dtxp_...), on one line." ;;
    dtx_*) refuse "The publishable key command printed an API key, not a publishable key. An API key must never reach a browser or device: have your server mint a publishable key (--create-publishable-key) and send that." ;;
  esac
  write_config
}

# read_answer FILE STATUS: reads a response body into the p_ variables.
read_answer() {
  p_kind="" p_model_json="" p_scores="" p_result="" p_code="" p_code_json="" p_message=""
  p_message_json="" p_help="" p_help_json="" p_details="" p_details_json="" p_rows=""
  awk -v status="$2" -v mint="$minting" "$AWK_READ" "$1" >"$work/answer"
  while IFS= read -r line; do
    case $line in
      kind=*) p_kind=${line#kind=} ;;
      model_json=*) p_model_json=${line#model_json=} ;;
      scores=*) p_scores=${line#scores=} ;;
      result=*) p_result=${line#result=} ;;
      code=*) p_code=${line#code=} ;;
      code_json=*) p_code_json=${line#code_json=} ;;
      message=*) p_message=${line#message=} ;;
      message_json=*) p_message_json=${line#message_json=} ;;
      help=*) p_help=${line#help=} ;;
      help_json=*) p_help_json=${line#help_json=} ;;
      details_json=*) p_details_json=${line#details_json=} ;;
      detail=*) p_details="${p_details}${p_details:+
}${line#detail=}" ;;
      row=*) p_rows="${p_rows}${p_rows:+
}${line#row=}" ;;
    esac
  done <"$work/answer"
}

# attempt: sends $work/request once. Returns 0 with a result in the p_ variables, or 1 with
# the error in the e_ variables and $retryable saying whether another try may succeed.
attempt() {
  no_error
  retryable=""
  rm -f "$work/body" "$work/headers"

  # curl runs inside the directory and names its files without a path, so no path has to
  # survive the translation Windows shells apply to arguments. -q: a personal .curlrc could
  # add output this cannot read.
  http=$(cd "$work" && curl -q -sS -K config --max-time "$timeout" --max-filesize 1048576 \
    --data-binary @request -o body -D headers -w '%{http_code}' \
    "$base_url$endpoint" 2>curl-errors)
  curl_status=$?

  if [ "$curl_status" -ne 0 ]; then
    e_kind=Network e_exit=17 retryable=1
    if [ "$curl_status" -eq 28 ]; then
      e_message="The API did not answer within $timeout seconds."
    else
      e_message="The API could not be reached."
    fi
    e_message_json="\"$e_message\""
    return 1
  fi

  [ -f "$work/body" ] || : >"$work/body"
  [ -f "$work/headers" ] || : >"$work/headers"
  now=$(date +%s)
  e_retry_after=$(awk -v now="$now" "$AWK_RETRY_AFTER" "$work/headers")
  read_answer "$work/body" "$http"

  case $p_kind in
    result | key)
      e_retry_after=""
      return 0
      ;;
    error)
      e_code=$p_code e_code_json=$p_code_json e_status=$http
      e_message=$p_message e_message_json=$p_message_json
      e_help=$p_help e_help_json=$p_help_json
      e_details=$p_details e_details_json=$p_details_json
      kind_of_code "$e_code"
      case $e_code in
        rate_limited | overloaded | auth_unavailable | metering_unavailable | analysis_failed | analysis_timeout)
          retryable=1
          ;;
      esac
      ;;
    *)
      # Not the API's answer: most likely a proxy's page. A 502 to 504 from a proxy is as
      # passing as the API's own.
      e_kind=Detoxify e_exit=10 e_code=unexpected_response e_code_json='"unexpected_response"'
      e_status=$http
      e_message="The API answered with an unexpected response (HTTP $http)."
      e_message_json="\"$e_message\""
      case $http in
        502 | 503 | 504) retryable=1 ;;
      esac
      ;;
  esac
  return 1
}

# send: sends $work/request until it is answered, with retries. Returns with the answer in
# the p_ variables, or exits with the error.
send() {
  retry=0
  refreshed=""
  while :; do
    # The key command is not run until a request is about to need its key: a text answered
    # from the cache never runs it.
    if [ -n "$key_command" ] && [ -z "$credential" ]; then
      fetch_key
    fi
    if attempt; then
      return 0
    fi
    # An expired publishable key is not a failure to wait out: with a command to ask, get
    # another and send the same request at once. Once only, so that a command which keeps
    # printing expired keys ends as the error it is.
    if [ "$e_code" = publishable_key_expired ] && [ -n "$key_command" ] && [ -z "$refreshed" ]; then
      refreshed=1
      fetch_key
      continue
    fi
    if [ -z "$retryable" ] || [ "$retry" -ge "$max_retries" ]; then
      fail
    fi
    # The server's Retry-After if it gave one, else a backoff that doubles, with jitter.
    wait=$(awk -v given="$e_retry_after" -v retry="$retry" -v most="$MAX_RETRY_AFTER" -v salt="$$" '
      BEGIN {
        if (given != "") wait = given + 0
        else {
          srand(); srand(srand() % 100000 * 31 + salt + retry)
          wait = 0.5 * 2 ^ retry * (0.5 + rand())
        }
        if (wait > most) wait = most
        printf (wait == int(wait) ? "%d" : "%.3f"), wait
      }')
    wait_for "$wait"
    retry=$((retry + 1))
  done
}

# wait_for SECONDS. Tests set DETOXIFY_SH_TEST_WAITS to a file: each wait is then written
# there instead of being slept through.
wait_for() {
  if [ -n "${DETOXIFY_SH_TEST_WAITS-}" ]; then
    printf '%s\n' "$1" >>"$DETOXIFY_SH_TEST_WAITS"
  else
    # Every sleep in use takes a fraction; one that does not gets the next whole second.
    sleep "$1" 2>/dev/null || sleep "$(awk -v s="$1" 'BEGIN { printf "%d", s + 1 }')"
  fi
}

# --- the cache -----------------------------------------------------------------------------
# One file per result, named by a hash of the address, the model if one was named, and the
# text, holding when it was fetched and the result: never the text. A result is used for six hours from when it was
# fetched; reading it does not extend that, but does mark it recently used, and the least
# recently used go once there are more than the size allows.

hasher=""
if [ "$cache" = 1 ]; then
  if command -v sha256sum >/dev/null 2>&1; then
    hasher=sha256sum
  elif command -v shasum >/dev/null 2>&1; then
    hasher=shasum
  elif command -v openssl >/dev/null 2>&1; then
    hasher=openssl
  else
    # Nothing to name entries with: every text is fetched.
    cache=0
  fi
fi

# sha256: prints the SHA-256 of its standard input, in hexadecimal.
sha256() {
  case $hasher in
    sha256sum) sha256sum | cut -d ' ' -f 1 ;;
    shasum) shasum -a 256 | cut -d ' ' -f 1 ;;
    openssl) openssl dgst -sha256 | sed 's/^.*= *//' ;;
  esac
}

# cache_key FILE: prints the name of that text's entry, or nothing if it could not be made.
# With no model named it is what it was before there were models to name, so results kept
# then are still found. A named model's has a hash and a prefix of its own, so that no text
# can be taken for a model and a text. The prefix says how many scores a result may hold:
# an entry written under "v2-", when that was six, is not found.
cache_key() {
  hash=$({
    printf '%s\n' "$base_url"
    [ -z "$model" ] || printf '%s\n' "$model"
    cat "$1"
  } | sha256)
  case $hash in
    *[!0-9a-f]* | '') ;;
    *) printf '%s%s\n' "${model:+v3-}" "$hash" ;;
  esac
}

# cache_read KEY: 0 with the result in the p_ variables, or 1.
cache_read() {
  entry=$cache_dir/$1
  [ -f "$entry" ] || return 1
  fetched=""
  IFS= read -r fetched <"$entry" 2>/dev/null
  now=$(date +%s)
  case $fetched in
    '' | *[!0-9]*) age=-1 ;;
    *) age=$((now - fetched)) ;;
  esac
  if [ "$age" -ge 0 ] && [ "$age" -lt "$CACHE_MAX_AGE" ]; then
    sed 1d "$entry" >"$work/kept" 2>/dev/null
    read_answer "$work/kept" 200
    if [ "$p_kind" = result ]; then
      touch "$entry" 2>/dev/null
      return 0
    fi
  fi
  rm -f "$entry" 2>/dev/null
  return 1
}

# cache_write KEY: keeps $p_result. A cache that cannot be written is not an error.
cache_write() {
  mkdir -p "$cache_dir" 2>/dev/null || return 0
  # Written beside the entry and moved into place, so a reader never sees half of one.
  printf '%s\n%s\n' "$(date +%s)" "$p_result" >"$cache_dir/.$1.$$" 2>/dev/null &&
    mv -f "$cache_dir/.$1.$$" "$cache_dir/$1" 2>/dev/null ||
    rm -f "$cache_dir/.$1.$$" 2>/dev/null
  cache_entries | awk -v keep="$cache_size" 'NR > keep' | while IFS= read -r entry; do
    rm -f "$cache_dir/$entry"
  done
}

# --- one segment ---------------------------------------------------------------------------

# analyze_one: scores the text in $work/segment, from the cache or from the API with
# retries. Returns with the result in the p_ variables, or exits with the error.
analyze_one() {
  key=""
  if [ "$cache" = 1 ]; then
    key=$(cache_key "$work/segment")
    if [ -n "$key" ] && cache_read "$key"; then return 0; fi
  fi

  # No model named is no "model" sent: the request it always was.
  {
    printf '{"text":'
    {
      cat "$work/segment"
      printf 'X\n'
    } | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | awk "$AWK_STRING"
    printf '%s}' "${model:+,\"model\":$model_json}"
  } >"$work/request"

  send
  [ -z "$key" ] || cache_write "$key"
  return 0
}

# --- a new publishable key -----------------------------------------------------------------

# Mints a key, prints it and ends the run. The body holds only the locks asked for, under
# the API's names. It is never cached: every key is a new one.
if [ -n "$create_key" ]; then
  body=""
  [ -z "${o_expires_in+set}" ] || body="\"expires_in\":$o_expires_in"
  if [ -n "$have_origins" ]; then
    list=""
    printf '%s\n' "$origins" >"$work/origins"
    while IFS= read -r origin; do
      list="${list}${list:+,}$(json_string "$origin")"
    done <"$work/origins"
    body="${body}${body:+,}\"allowed_origins\":[$list]"
  fi
  [ -z "${o_device_key+set}" ] ||
    body="${body}${body:+,}\"device_key\":$(json_string "$o_device_key")"
  [ -z "${o_max_units+set}" ] || body="${body}${body:+,}\"max_units\":$o_max_units"
  [ -z "${o_label+set}" ] || body="${body}${body:+,}\"label\":$(json_string "$o_label")"
  printf '{%s}' "$body" >"$work/request"

  endpoint=/v1/publishable-keys
  minting=1
  send
  if [ -z "$quiet" ]; then
    if [ "$format" = table ]; then
      printf '%s\n' "$p_rows"
    else
      printf '%s\n' "$p_result"
    fi
  fi
  exit 0
fi

# --- the whole text ------------------------------------------------------------------------

bytes=$(wc -c <"$work/text" | tr -d ' ')
model_json=""
[ -z "$model" ] || model_json=$(json_string "$model")

# A character takes at least as many bytes as UTF-16 code units, so a text this short in
# bytes needs no counting.
if [ "$split" = 1 ] && [ "$bytes" -gt "$text_limit" ]; then
  od -An -v -tu1 "$work/text" | awk -v limit="$text_limit" "$AWK_SEGMENTS" >"$work/segments"
else
  printf '0 %s\n' "$bytes" >"$work/segments"
fi

: >"$work/scores"
: >"$work/results"
first_model=""
count=0
# The segments are sent one after another; the first error ends the run.
while read -r offset length; do
  if [ "$offset" -eq 0 ] && [ "$length" -eq "$bytes" ]; then
    cp "$work/text" "$work/segment"
  else
    tail -c "+$((offset + 1))" "$work/text" | head -c "$length" >"$work/segment"
  fi
  analyze_one
  count=$((count + 1))
  [ -n "$first_model" ] || first_model=$p_model_json
  printf '%s\n' "$p_scores" >>"$work/scores"
  printf '%s\n' "$p_result" >>"$work/results"
done <"$work/segments"

# --- output --------------------------------------------------------------------------------

highest=$(awk "$AWK_HIGHEST" "$work/scores")

if [ -z "$quiet" ]; then
  if [ "$format" = table ]; then
    if [ -n "$segments" ]; then
      awk -v many="$count" "$AWK_TABLE" "$work/scores"
    else
      printf '%s\n' "$highest" | awk "$AWK_TABLE"
    fi
  elif [ -n "$segments" ]; then
    awk 'BEGIN { ORS = ""; print "[" } { print (NR > 1 ? "," : "") $0 } END { print "]\n" }' \
      "$work/results"
  else
    printf '{"model":%s,"scores":{%s}}\n' \
      "$first_model" "$(printf '%s\n' "$highest" | awk "$AWK_SCORES")"
  fi
fi

if [ -n "$threshold" ]; then
  # Any score there is: one the model does not return reaches nothing.
  printf '%s\n' "$highest" | awk -v t="$threshold" \
    '{ for (i = 1; i <= NF; i++) if ($i != "-" && $i + 0 >= t + 0) hit = 1 } END { exit !hit }' &&
    exit 1
fi
exit 0
