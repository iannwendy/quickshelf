#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

run_with_timeout() {
  local timeout_secs="$1"
  shift
  "$@" &
  local cmd_pid=$!
  (
    sleep "$timeout_secs"
    if kill -0 "$cmd_pid" 2>/dev/null; then
      echo "Error: Command timed out after ${timeout_secs}s: $*" >&2
      kill -TERM "$cmd_pid" 2>/dev/null || true
      sleep 2
      kill -KILL "$cmd_pid" 2>/dev/null || true
    fi
  ) >/dev/null 2>&1 &
  local watcher_pid=$!

  set +e
  wait "$cmd_pid"
  local status=$?
  set -e

  kill "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true
  return "$status"
}

echo "=== Step 1: Build local QuickShelf.app ==="
"$ROOT_DIR/scripts/build_app.sh"

APP_BIN="$ROOT_DIR/dist/QuickShelf.app/Contents/MacOS/QuickShelf"
if [[ ! -x "$APP_BIN" ]]; then
  echo "Error: QuickShelf executable missing at $APP_BIN" >&2
  exit 1
fi

echo "=== Step 2: Run --e2e-lifecycle-probe (headless AppKit, 4 content types, multi-shelf, Quick Actions, 250 cycles) ==="
QUICKSHELF_HEADLESS_TEST=1 run_with_timeout 90 "$APP_BIN" --e2e-lifecycle-probe

echo "=== Step 3: Verify headless idle launch, RSS (< 80 MB), and clean SIGTERM shutdown ==="
LIVE_LOG="$(mktemp -t quickshelf-live.XXXXXX)"
APP_PID=""

cleanup() {
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill -TERM "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  rm -f "$LIVE_LOG"
}
trap cleanup EXIT

"$APP_BIN" --headless-idle-probe >"$LIVE_LOG" 2>&1 &
APP_PID=$!

sleep 1.2
if ! kill -0 "$APP_PID" 2>/dev/null; then
  echo "Error: QuickShelf exited prematurely in GUI mode" >&2
  cat "$LIVE_LOG" >&2 || true
  exit 1
fi

RSS_KB="$(ps -o rss= -p "$APP_PID" | tr -d ' ')"
RSS_MB="$(awk "BEGIN { printf \"%.2f\", ${RSS_KB:-0} / 1024 }")"
echo "Live GUI idle RSS: ${RSS_MB} MB (${RSS_KB} KB)"

if [[ "${RSS_KB:-0}" -gt 81920 ]]; then
  echo "Error: Live GUI idle RSS exceeded 80 MB (${RSS_MB} MB)" >&2
  exit 1
fi

kill -TERM "$APP_PID"
WAITED=0
while kill -0 "$APP_PID" 2>/dev/null && [[ "$WAITED" -lt 25 ]]; do
  sleep 0.2
  WAITED=$((WAITED + 1))
done
if kill -0 "$APP_PID" 2>/dev/null; then
  echo "Error: QuickShelf did not exit within 5s after SIGTERM" >&2
  kill -KILL "$APP_PID" 2>/dev/null || true
  exit 1
fi

wait "$APP_PID"
EXIT_CODE=$?
APP_PID=""
trap - EXIT
rm -f "$LIVE_LOG"

if [[ "$EXIT_CODE" -ne 0 ]]; then
  echo "Error: QuickShelf exited with non-zero code $EXIT_CODE on SIGTERM" >&2
  exit "$EXIT_CODE"
fi

echo "=== Step 4: Offline check in Sources/ ==="
if grep -rnE "URLSession|NWConnection|CFSocket|Network\.framework|WKWebView|CFNetwork|NSURLConnection|curl|wget" "$ROOT_DIR/Sources" >/dev/null 2>&1; then
  echo "Error: Unexpected networking API reference in Sources/" >&2
  exit 1
fi

echo "Live verification passed cleanly (SIGTERM exit=0, idle RSS=${RSS_MB} MB)."
