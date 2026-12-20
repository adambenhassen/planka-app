#!/usr/bin/env bash
# xvfb-run -a bash dev/check_linux_keyring.sh <unpacked planka_app>
# Append --no-keyring to demonstrate the retained-file failure.
set -euo pipefail

BIN=$1
if [[ ${2:-} != --session ]]; then
  # D-Bus must also inherit the private profile for any services it activates.
  WORK=$(mktemp -d)
  trap 'rm -rf "$WORK"' EXIT
  export HOME=$WORK XDG_DATA_HOME=$WORK/data XDG_CONFIG_HOME=$WORK/config \
    XDG_CACHE_HOME=$WORK/cache XDG_RUNTIME_DIR=$WORK/run
  mkdir -m 700 "$XDG_RUNTIME_DIR"
  unset GNOME_KEYRING_CONTROL
  dbus-run-session -- bash "$0" "$BIN" --session "${2:-}"
  exit
fi

if [[ $3 == --no-keyring ]]; then
  # Prevent D-Bus from activating a Secret Service on demand.
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/absent"
else
  printf '%s' test | gnome-keyring-daemon --unlock --components=secrets
  gnome-keyring-daemon --start --components=secrets
fi

PROFILE=$HOME/.planka_app
mkdir -m 700 "$PROFILE"
jq -cn --rawfile token /proc/sys/kernel/random/uuid \
  '[{serverUrl:"https://planka.invalid", userId:"1", displayName:"Test", token:($token | rtrimstr("\n"))}]' \
  >"$HOME/seed.json"
cp "$HOME/seed.json" "$PROFILE/accounts"
# A stale selection makes restore() await the account list and then show
# sign-in without contacting the fake server. The first frame is only a spinner.
printf '%s' 'https://planka.invalid#2' >"$PROFILE/currentAccountId"

"$BIN" >/dev/null 2>&1 &
PID=$!
trap 'kill "$PID" 2>/dev/null || true' EXIT
LOADED=false
for _ in $(seq 1 30); do
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "planka_app exited before loading accounts"
    exit 1
  fi
  if import -window root png:- | convert - -colorspace Gray -resize 200% png:- |
      tesseract stdin stdout --psm 11 2>/dev/null | tr '\n' ' ' |
      grep -i 'sign in to your server' >/dev/null; then
    LOADED=true
    break
  fi
  sleep 1
done

if [[ $LOADED != true ]]; then
  echo "planka_app did not reach sign-in after restoring the profile"
  exit 1
fi
if [[ -e "$PROFILE/accounts" ]]; then
  echo "migration failed: $PROFILE/accounts still exists"
  # Reserve this status for the negative control, never a setup or OCR failure.
  if cmp -s "$HOME/seed.json" "$PROFILE/accounts"; then
    exit 42
  fi
  exit 1
fi

# The plugin stores all keys in one JSON object. A successful search alone
# does not prove that the accounts value made it into that object.
if ! secret-tool search account app.planka.planka_app.secureStorage 2>/dev/null |
    sed -n 's/^secret = //p' |
    jq -es --slurpfile seed "$HOME/seed.json" \
      'length == 1 and (.[0].accounts | fromjson) == $seed[0]' >/dev/null 2>&1; then
  echo "seeded account not found in Secret Service"
  exit 1
fi
echo "ok: seeded account found in Secret Service and accounts file removed"
