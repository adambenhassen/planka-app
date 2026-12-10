#!/usr/bin/env bash
# Launches an unpacked Linux bundle and checks that its window appears and the
# process is still alive 15 seconds later, so a crash on the first frames fails
# the run. Needs a virtual display:
#   xvfb-run -a bash dev/smoke_linux.sh <path-to-planka_app>
set -euo pipefail

BIN=$1
LOG=$(mktemp)

"$BIN" >"$LOG" 2>&1 &
PID=$!
trap 'kill "$PID" 2>/dev/null || true' EXIT

window_shown() {
  xdotool search --onlyvisible --name planka >/dev/null 2>&1
}

for _ in $(seq 1 60); do
  window_shown && break
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "planka_app exited before showing a window"
    cat "$LOG"
    exit 1
  fi
  sleep 1
done

if ! window_shown; then
  echo "no planka window after 60s"
  cat "$LOG"
  exit 1
fi

sleep 15
if ! kill -0 "$PID" 2>/dev/null; then
  echo "planka_app crashed after showing its window"
  cat "$LOG"
  exit 1
fi

echo "ok: window shown and process alive after 15s"
