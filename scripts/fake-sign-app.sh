#!/usr/bin/env bash
# Fake-sign the main executable with identity
# entitlements before zipping the IPA.
#
# Why: the Release build is unsigned
# (CODE_SIGNING_ALLOWED=NO) -> no LC_CODE_SIGNATURE,
# no entitlements. TrollStore preserves entitlements
# already on the binary when re-signing on install;
# with none, the installed app has no
# application-identifier and iOS refuses the document
# picker's in-place folder grant (picker returns
# cancelled after tapping Open; mount never works).
# ldid -S<entitlements> is the documented TrollStore
# pre-signing flow. See
# docs/MOUNT-ENTITLEMENTS-20261230.md.
#
# Usage: scripts/fake-sign-app.sh <path-to-.app>
set -euo pipefail
cd "$(dirname "$0")/.."

APP_PATH="${1:?usage: fake-sign-app.sh <path-to-.app>}"
ENTS="Packaging/PlayBoxPlus.entitlements"
test -d "$APP_PATH"
test -f "$ENTS"

if ! command -v ldid >/dev/null 2>&1; then
  echo "ldid not found; installing via Homebrew"
  brew install ldid
fi

EXE_NAME=$(python3 - "$APP_PATH/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f)["CFBundleExecutable"])
PY
)
EXE_PATH="$APP_PATH/$EXE_NAME"
test -f "$EXE_PATH"

echo "Fake-signing $EXE_PATH with $ENTS"
ldid -S"$ENTS" "$EXE_PATH"

# Gate: never ship an identity-less package again.
# The application-identifier suffix must equal the
# bundle id or the folder-picker grant breaks.
DUMPED=$(ldid -e "$EXE_PATH")
echo "Embedded entitlements:"
echo "$DUMPED"
echo "$DUMPED" | grep -q \
  "PLAYBOX001.com.blmay.playboxplus" || {
  echo "ERROR: application-identifier missing from" \
       "fake-signed binary; refusing to package" >&2
  exit 1
}
echo "Fake-sign OK: application-identifier embedded"
