#!/usr/bin/env bash
# Launches two copies of an unpacked Linux bundle with the same fresh profile.
# It checks that the first shows sign-in, the second shows the already-open
# message, and the first stays on sign-in. The window title does not tell the
# sign-in screen from an error screen, so each window is read by OCR. Needs a
# virtual display:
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
SECOND_PID=
"$BIN" >"$LOG" 2>&1 &
PID=$!
trap 'if [[ -n "$SECOND_PID" ]]; then kill "$SECOND_PID" 2>/dev/null || true; fi; kill "$PID" 2>/dev/null || true' EXIT

window_for_pid() {
  local target_pid=$1 window_id window_pid
  while read -r window_id; do
    window_pid=$(xdotool getwindowpid "$window_id" 2>/dev/null || true)
    if [[ "$window_pid" == "$target_pid" ]]; then
      printf '%s\n' "$window_id"
      return 0
    fi
  done < <(xdotool search --onlyvisible --name planka 2>/dev/null || true)
  return 1
}

capture_window_text() {
  local window_id=$1 name=$2
  xdotool windowraise "$window_id" 2>>"$TOOLS_LOG" || return 1
  import -window "$window_id" "$WORK/$name-screen.png" 2>>"$TOOLS_LOG" ||
    return 1
  convert "$WORK/$name-screen.png" -colorspace Gray -resize 200% \
    "$WORK/$name-ocr.png" ||
    return 1
  tesseract "$WORK/$name-ocr.png" "$WORK/$name-ocr" --psm 11 \
    >/dev/null 2>>"$TOOLS_LOG" || return 1
  # tesseract can break lines at word boundaries, so join them before matching.
  OCR_TEXT=$(tr '\n' ' ' <"$WORK/$name-ocr.txt")
}

# The subtitle is matched alone: the "Server URL" field label sits on the
# outlined field's border, and tesseract reads it in pieces.
screen_is_sign_in() {
  capture_window_text "$1" first || return 1
  grep -qi 'sign in to your server' <<<"$OCR_TEXT"
}

screen_is_already_open() {
  capture_window_text "$1" second || return 1
  # Sparse OCR can split the centered notice into separate text blocks.
  grep -qi 'already' <<<"$OCR_TEXT" &&
    grep -qi 'this profile' <<<"$OCR_TEXT"
}

FIRST_WINDOW=
for _ in $(seq 1 60); do
  FIRST_WINDOW=$(window_for_pid "$PID" || true)
  [[ -n "$FIRST_WINDOW" ]] && break
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "planka_app exited before showing a window"
    cat "$LOG"
    exit 1
  fi
  sleep 1
done

if [[ -z "$FIRST_WINDOW" ]]; then
  echo "no planka window after 60s"
  cat "$LOG"
  exit 1
fi

for _ in $(seq 1 30); do
  screen_is_sign_in "$FIRST_WINDOW" && break
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "planka_app exited before showing the sign-in screen"
    cat "$LOG"
    exit 1
  fi
  sleep 1
done

if ! screen_is_sign_in "$FIRST_WINDOW"; then
  echo "no sign-in screen within 30s of the window; screen text:"
  cat "$WORK/first-ocr.txt" 2>/dev/null || true
  echo "screenshot and OCR tool stderr:"
  cat "$TOOLS_LOG" 2>/dev/null || true
  cat "$LOG"
  exit 1
fi

SECOND_LOG=$WORK/second-app.log
"$BIN" >"$SECOND_LOG" 2>&1 &
SECOND_PID=$!
SECOND_WINDOW=
for _ in $(seq 1 60); do
  SECOND_WINDOW=$(window_for_pid "$SECOND_PID" || true)
  [[ -n "$SECOND_WINDOW" ]] && break
  if ! kill -0 "$SECOND_PID" 2>/dev/null; then
    echo "second planka_app exited before showing the already-open message"
    cat "$SECOND_LOG"
    exit 1
  fi
  sleep 1
done

if [[ -z "$SECOND_WINDOW" ]]; then
  echo "no second planka window after 60s"
  cat "$SECOND_LOG"
  exit 1
fi

for _ in $(seq 1 30); do
  screen_is_already_open "$SECOND_WINDOW" && break
  if ! kill -0 "$SECOND_PID" 2>/dev/null; then
    echo "second planka_app exited before showing the already-open message"
    cat "$SECOND_LOG"
    exit 1
  fi
  sleep 1
done

if ! screen_is_already_open "$SECOND_WINDOW"; then
  echo "second window did not show the already-open message; screen text:"
  cat "$WORK/second-ocr.txt" 2>/dev/null || true
  echo "screenshot and OCR tool stderr:"
  cat "$TOOLS_LOG" 2>/dev/null || true
  cat "$SECOND_LOG"
  exit 1
fi

# Raising the first window can return before GTK repaints its exposed surface.
FIRST_STAYS_ON_SIGN_IN=false
for _ in $(seq 1 5); do
  if screen_is_sign_in "$FIRST_WINDOW"; then
    FIRST_STAYS_ON_SIGN_IN=true
    break
  fi
  sleep 1
done

if [[ "$FIRST_STAYS_ON_SIGN_IN" != true ]]; then
  echo "first window left sign-in after the second instance started; screen text:"
  cat "$WORK/first-ocr.txt" 2>/dev/null || true
  cat "$LOG"
  exit 1
fi

sleep 15
if ! kill -0 "$PID" 2>/dev/null; then
  echo "planka_app crashed after showing its window"
  cat "$LOG"
  exit 1
fi
if ! screen_is_sign_in "$FIRST_WINDOW"; then
  echo "sign-in screen gone after 15s; screen text:"
  cat "$WORK/first-ocr.txt" 2>/dev/null || true
  echo "screenshot and OCR tool stderr:"
  cat "$TOOLS_LOG" 2>/dev/null || true
  cat "$LOG"
  exit 1
fi

echo "ok: second instance shows already-open while the first stays on sign-in"
