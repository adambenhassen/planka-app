#!/usr/bin/env bash
# Checks built Android APKs: the application ID must be the published one, and
# the signing block must carry no dependency metadata (F-Droid rejects it).
#
# Usage: dev/check_android_apk.sh APK [APK ...]
set -euo pipefail

EXPECTED_ID="io.github.adambenhassen.kanban"
DEV=$(cd "$(dirname "$0")" && pwd)
AAPT2=$(find "${ANDROID_HOME:?ANDROID_HOME is not set}/build-tools" -name aapt2 2>/dev/null | sort -V | tail -1)
if [ -z "$AAPT2" ]; then
  echo "aapt2 not found under $ANDROID_HOME/build-tools" >&2
  exit 1
fi

status=0
for apk in "$@"; do
  badging=$(mktemp)
  "$AAPT2" dump badging "$apk" > "$badging"
  if grep -Fq "package: name='$EXPECTED_ID' " "$badging"; then
    echo "ok: $apk application ID is $EXPECTED_ID"
  else
    echo "$apk: application ID is not $EXPECTED_ID" >&2
    status=1
  fi
  rm -f "$badging"
  python3 "$DEV/check_apk.py" "$apk" || status=1
done
exit $status
