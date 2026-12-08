#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

export QUICKSHELF_HEADLESS_TEST=1

TESTING_PLUGIN_DIR="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"

SWIFT_TEST_ARGS=(
  --disable-xctest
  --enable-swift-testing
  --no-parallel
)

if [[ -d "$TESTING_PLUGIN_DIR" ]]; then
  SWIFT_TEST_ARGS+=(-Xswiftc -plugin-path -Xswiftc "$TESTING_PLUGIN_DIR")
fi

run_with_timeout() {
  local timeout_secs="$1"
  shift
  "$@" &
  local cmd_pid=$!
  (
    sleep "$timeout_secs"
    if kill -0 "$cmd_pid" 2>/dev/null; then
      echo "Error: Test command timed out after ${timeout_secs}s" >&2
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

echo "Running QuickShelfCoreTests..."
run_with_timeout 120 swift test "${SWIFT_TEST_ARGS[@]}" --filter QuickShelfCoreTests

echo "Running QuickShelfUITests (--no-parallel for shared NSApplication/CoreDrag safety)..."
run_with_timeout 180 swift test "${SWIFT_TEST_ARGS[@]}" --filter QuickShelfUITests
