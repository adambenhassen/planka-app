#!/usr/bin/env bash
# Launches an unpacked Linux bundle with a fresh profile and checks that its
# window appears, that the sign-in screen renders, and that the process and
# screen still show it 15 seconds later. The window title does not tell the
# sign-in screen from an error screen, so the screen is read by OCR of a
# screenshot. Needs a virtual display:
#   xvfb-run -a bash dev/smoke_linux.sh <path-to-planka_app>
set -euo pipefail

BIN=$1
WORK=$(mktemp -d)

# A fresh profile has no saved account, so the router redirects to /login.
export HOME=$WORK/home XDG_DATA_HOME=$WORK/data \
  XDG_CACHE_HOME=$WORK/cache XDG_CONFIG_HOME=$WORK/config
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME"

LOG=$WORK/app.log
# stderr of the screenshot and OCR tools, printed when the sign-in check fails.
TOOLS_LOG=$WORK/tools.log
"$BIN" >"$LOG" 2>&1 &
PID=$!
trap 'kill "$PID" 2>/dev/null || true' EXIT

window_shown() {
  xdotool search --onlyvisible --name planka >/dev/null 2>&1
}

# Sets OCR_TEXT to what the screen shows and succeeds when it is the sign-in
# screen. The subtitle is matched alone: the "Server URL" field label sits on
# the outlined field's border, and tesseract reads it in pieces.
screen_is_sign_in() {
  import -window root "$WORK/screen.png" 2>>"$TOOLS_LOG" || return 1
  convert "$WORK/screen.png" -colorspace Gray -resize 200% "$WORK/ocr.png" ||
    return 1
  tesseract "$WORK/ocr.png" "$WORK/ocr" --psm 11 >/dev/null 2>>"$TOOLS_LOG" ||
    return 1
  # tesseract can break lines at word boundaries, so join them before matching.
  OCR_TEXT=$(tr '\n' ' ' <"$WORK/ocr.txt")
  grep -qi 'sign in to your server' <<<"$OCR_TEXT"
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

for _ in $(seq 1 30); do
  screen_is_sign_in && break
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "planka_app exited before showing the sign-in screen"
    cat "$LOG"
    exit 1
  fi
  sleep 1
done

if ! screen_is_sign_in; then
  echo "no sign-in screen within 30s of the window; screen text:"
  cat "$WORK/ocr.txt" 2>/dev/null || true
  echo "screenshot and OCR tool stderr:"
  cat "$TOOLS_LOG" 2>/dev/null || true
  cat "$LOG"
  exit 1
fi

sleep 15
if ! kill -0 "$PID" 2>/dev/null; then
  echo "planka_app crashed after showing its window"
  cat "$LOG"
  exit 1
fi
if ! screen_is_sign_in; then
  echo "sign-in screen gone after 15s; screen text:"
  cat "$WORK/ocr.txt" 2>/dev/null || true
  echo "screenshot and OCR tool stderr:"
  cat "$TOOLS_LOG" 2>/dev/null || true
  cat "$LOG"
  exit 1
fi

echo "ok: sign-in screen shown and process alive after 15s"
