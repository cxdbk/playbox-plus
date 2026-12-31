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
BUNDLE_ID=$(python3 - "$APP_PATH/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f)["CFBundleIdentifier"])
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
  "PLAYBOX001.$BUNDLE_ID" || {
  echo "ERROR: application-identifier missing from" \
       "fake-signed binary; refusing to package" >&2
  exit 1
}
echo "Fake-sign OK: application-identifier embedded"

# Gate: no strong import of Swift runtime symbols the
# iOS 16 runtime does not export. Xcode 27 emits
# swift_initEnumMetadataSingleCase for single-case
# enum metadata; iOS 16.4.1 dyld kills the app
# pre-main (white-screen flash) while iOS 27 runs
# fine (1.8.251/252 iPad). Use a struct route instead
# of a single-case enum.
if nm -u "$EXE_PATH" 2>/dev/null | grep -q \
  "swift_initEnumMetadataSingleCase"; then
  echo "ERROR: binary strongly imports" \
       "swift_initEnumMetadataSingleCase (missing" \
       "on iOS 16); refusing to package" >&2
  exit 1
fi
echo "iOS 16 runtime symbol gate OK"
