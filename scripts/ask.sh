#!/usr/bin/env bash
# Ask through a web form. The engine reads the inputs, writes the destinations,
# and echoes the answer once. Only file outputs produce ANSWER/RESULT markers.
set -euo pipefail

HOST=0.0.0.0
PORT=8787
TIMEOUT=300
TIMEOUT_GRACE=30
OPEN_BROWSER=1
FORCE=0
THEME=""
SCHEMA=""
CONFIG=""
TITLE=""
DESCRIPTION=""
outputs=()

cancel() {
  echo "The user closed the form without submitting. Nothing was saved. Do not assume the recommended answers. Ask in chat whether to continue." >&2
  exit 130
}
trap cancel INT

usage() {
  cat <<'EOF'
Usage: ask.sh --schema SPEC [options]
  --schema SPEC       file, URL, inline schema, record:<topic>, or '-' for stdin
  --config SPEC       defaults input, including record:<topic> for the last answer
  --title TEXT        title shown at the top of the form
  --description TEXT  one-line context under the title
  --output DEST       record:<topic>, record:<workspace>/<topic>, file, or '-' for stdout
                      repeat to combine; default: record:<title or schema filename>
  --host IP           bind address (default: 0.0.0.0)
  --port N            bind port, 0 = random (default: 8787; retried as 0 if busy)
  --timeout N         countdown in seconds, 0 = forever (default: 300)
  --open|--no-open    open the form in a browser (default) or just announce the URL
  --force             overwrite existing answers
  --theme CSS         stylesheet layered over the web UI

Exit 130 means "Exit without saving" with no prior save, or Ctrl+C in the terminal.
On exit 130, ask in chat whether to continue and wait for a reply. On exit 6,
fix the input and rerun. For any other non-zero exit, fall back to plain text.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --schema) SCHEMA="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --title) TITLE="$2"; shift 2 ;;
    --description) DESCRIPTION="$2"; shift 2 ;;
    --output) outputs+=("$2"); shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --open) OPEN_BROWSER=1; shift ;;
    --no-open) OPEN_BROWSER=0; shift ;;
    --force) FORCE=1; shift ;;
    --theme) THEME="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$SCHEMA" ] || { echo "--schema is required" >&2; exit 2; }
BINARY="${SCHEMAUI_BIN:-schemaui}"
command -v "$BINARY" >/dev/null 2>&1 || { echo "schemaui binary not found (set SCHEMAUI_BIN or install schemaui-cli)." >&2; exit 3; }
if ! "$BINARY" record-dir --help </dev/null >/dev/null 2>&1; then
  echo "Upgrade to schemaui-cli 0.10.0 or later using bash scripts/install.sh." >&2
  exit 3
fi

if [ "${#outputs[@]}" -eq 0 ]; then
  name="$TITLE"
  if [ -z "$name" ] && [ -f "$SCHEMA" ]; then
    name="${SCHEMA##*/}"
    case "$name" in ?*.*) name="${name%.*}" ;; esac
  fi
  slug="$(printf '%s' "$name" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cs 'a-z0-9' '-' | sed 's/^-//;s/-$//')"
  outputs=("record:${slug:-question}")
fi
output_args=()
answer=""
has_stdout=0
for dest in "${outputs[@]}"; do
  case "$dest" in
    -) [ "$has_stdout" -eq 0 ] || continue; has_stdout=1 ;;
    record:*) ;;
    *) [ -n "$answer" ] || answer="$dest"
       mkdir -p -- "$(dirname -- "$dest")" || exit 6 ;;
  esac
  output_args+=(-o "$dest")
done
[ "$has_stdout" -eq 1 ] || output_args+=(-o -)

# A busy preferred port may need a second launch after the engine reads stdin.
# Keep those bytes in memory only for a possible retry.
replay_input=0
if [ "$PORT" -ne 0 ] && { [ "$SCHEMA" = "-" ] || [ "$CONFIG" = "-" ]; }; then
  replay_input=1
  if LC_ALL=C IFS= read -r -d '' input; then
    echo "invalid NUL byte in schema or config on stdin" >&2
    exit 6
  fi
fi

open_browser() {
  [ "$OPEN_BROWSER" -eq 1 ] || return 0
  case "$(uname -s)" in
    Darwin) open "$1" >/dev/null 2>&1 || true ;;
    Linux) xdg-open "$1" >/dev/null 2>&1 || true ;;
    MINGW*|MSYS*|CYGWIN*) cmd.exe /c start "" "$1" >/dev/null 2>&1 || true ;;
  esac
}

lan_ip() {
  case "$(uname -s)" in
    Darwin) local iface
            iface="$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')" &&
              ipconfig getifaddr "$iface" 2>/dev/null ;;
    Linux) hostname -I 2>/dev/null | awk '{ for (i=1; i<=NF; ++i) if ($i ~ /^[0-9.]+$/) { print $i; exit } }' ;;
  esac
}

# A FIFO relays engine diagnostics as they arrive, without staging them on disk.
scratch="$(mktemp -d -t a2ui-ask.XXXXXX)"
child=""
watchdog=""
cleanup() {
  [ -z "$watchdog" ] || kill "$watchdog" 2>/dev/null || true
  [ -z "$child" ] || kill "$child" 2>/dev/null || true
  rm -f "$scratch/stderr" "$scratch/expired"
  rmdir "$scratch"
}
trap cleanup EXIT
trap 'exit 5' TERM
mkfifo "$scratch/stderr"

run_session() {
  local port="$1" url="" recorded="" bind_failed=0 code=0 line local_url ip
  local url_pattern='schemaui (web )?UI available at (https?://[^[:space:]]+)'
  set -- "$BINARY" web --host "$HOST" --port "$port" --schema "$SCHEMA"
  [ -n "$CONFIG" ] && set -- "$@" --config "$CONFIG"
  [ -n "$TITLE" ] && set -- "$@" --title "$TITLE"
  [ -n "$DESCRIPTION" ] && set -- "$@" --description "$DESCRIPTION"
  [ "$TIMEOUT" -gt 0 ] && set -- "$@" --timeout "$TIMEOUT"
  [ "$FORCE" -eq 1 ] && set -- "$@" --force
  [ -n "$THEME" ] && set -- "$@" --web-theme "$THEME"
  set -- "$@" "${output_args[@]}"

  if [ "$replay_input" -eq 1 ]; then
    # Open the FIFO before the short-lived input writer can interrupt the open.
    "$@" 2>"$scratch/stderr" < <(printf '%s' "$input") &
  else
    "$@" <&0 2>"$scratch/stderr" &
  fi
  child=$!
  if [ "$TIMEOUT" -gt 0 ]; then
    (
      sleep $((TIMEOUT + TIMEOUT_GRACE)) &
      timer=$!
      trap 'kill "$timer" 2>/dev/null || true; wait "$timer" 2>/dev/null || true; exit 0' TERM
      wait "$timer" || exit 0
      if kill -0 "$child" 2>/dev/null; then
        : > "$scratch/expired"
        kill -KILL "$child" 2>/dev/null || true
      fi
    ) </dev/null >/dev/null 2>&1 &
    watchdog=$!
  fi

  while IFS= read -r line; do
    printf '%s\n' "$line" >&2
    [ -z "$url" ] || continue
    case "$line" in
      "schemaui: record answer "*) [ -n "$recorded" ] || recorded="${line#schemaui: record answer }"; continue ;;
      *"failed to bind"*|*"address already in use"*|*"Address already in use"*) bind_failed=1 ;;
    esac
    if [[ "$line" =~ $url_pattern ]]; then
      url="${BASH_REMATCH[2]}"
      [ -z "$recorded" ] || answer="$recorded"
      local_url="$url"
      case "$url" in http://0.0.0.0:*|http://\[::\]:*) local_url="http://127.0.0.1:${url##*:}" ;; esac
      echo "SCHEMAUI_URL=$local_url"
      if [ "$local_url" != "$url" ]; then
        ip="$(lan_ip)" || ip=""
        [ -z "$ip" ] || echo "SCHEMAUI_LAN_URL=http://$ip:${url##*:}"
      fi
      [ -z "$answer" ] || echo "SCHEMAUI_ANSWER=$answer"
      open_browser "$local_url"
      echo "Form ready at $local_url"
    fi
  done < "$scratch/stderr"
  wait "$child" || code=$?
  child=""
  if [ -n "$watchdog" ]; then
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    watchdog=""
  fi
  if [ -e "$scratch/expired" ]; then
    echo "schemaui exceeded its ${TIMEOUT}s deadline and ${TIMEOUT_GRACE}s grace period. Session killed." >&2
    return 4
  fi
  [ "$code" -ne 130 ] || cancel
  if [ -z "$url" ]; then
    [ "$bind_failed" -eq 0 ] || return 7
    echo "schemaui rejected the schema or --config (see the error above). Fix it and ask again." >&2
    return 6
  fi
  case "$code" in
    0) return 0 ;;
    4) echo "Timed out after ${TIMEOUT}s waiting for the user; no answer was committed." >&2; return 4 ;;
    *) echo "schemaui exited with code $code; no answer was committed." >&2; return 5 ;;
  esac
}

code=0
run_session "$PORT" || code=$?
if [ "$code" -eq 7 ] && [ "$PORT" -ne 0 ]; then
  echo "Port $PORT unavailable; retrying with a random free port." >&2
  code=0
  run_session 0 || code=$?
fi
[ "$code" -eq 7 ] && code=5
if [ "$code" -eq 0 ] && [ -n "$answer" ]; then
  [ -f "$answer" ] || { echo "answer file missing: $answer" >&2; exit 5; }
  echo "SCHEMAUI_RESULT=$answer"
fi
exit "$code"
