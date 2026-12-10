#!/usr/bin/env bash
# Packs the release Linux bundle into planka-linux-x64.tar.gz. The bundle sits
# under a planka-linux-x64/ directory so the archive unpacks cleanly. Run after
# `flutter build linux --release`; used by both ci.yml and release.yml.
set -euo pipefail

cd "$(dirname "$0")/.."

BUNDLE=build/linux/x64/release/bundle
STAGE=planka-linux-x64
ARCHIVE=$STAGE.tar.gz

test -x "$BUNDLE/planka_app" || {
  echo "no release bundle at $BUNDLE; run flutter build linux --release first"
  exit 1
}

rm -rf "$STAGE" "$ARCHIVE"
cp -r "$BUNDLE" "$STAGE"
tar -czf "$ARCHIVE" "$STAGE"
rm -rf "$STAGE"
echo "ok: $ARCHIVE"
