#!/usr/bin/env bash
# Shared unsigned-IPA pipeline for alternative macOS CIs
# (Bitrise / Appcircle). Mirrors .github/workflows/build-ipa.yml:
# libtorrent XCFramework -> XcodeGen -> iPhone tests -> iPad UI
# tests -> Release build (no signing) -> unsigned IPA.
# Any test failure fails the script; no IPA is produced on failure
# paths before packaging, so a green build means tests passed.
set -euo pipefail
cd "$(dirname "$0")/.."

command -v xcodegen >/dev/null 2>&1 || brew install xcodegen
bash scripts/build-libtorrent-ios.sh
xcodegen generate
mkdir -p build

run_tests() {
  local label="$1" pattern="$2" bundle="$3"; shift 3
  local udid
  udid=$(xcrun simctl list devices available | grep -E "$pattern" | head -n 1 \
    | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/')
  echo "$label simulator UDID: $udid"
  if [ -z "$udid" ]; then
    echo "No $label simulator available; failing (tests must pass before packaging)."
    exit 1
  fi
  set -o pipefail
  xcodebuild test \
    -project PlayBoxPlus.xcodeproj \
    -scheme PlayBoxPlus \
    -destination "platform=iOS Simulator,id=$udid" \
    -resultBundlePath "$bundle" \
    CODE_SIGNING_ALLOWED=NO "$@" 2>&1 | tee "build/test-$label.log" || {
      grep -E 'error:|XCTAssert|Test Case.*failed|\*\* TEST FAILED' \
        "build/test-$label.log" | head -40 || true
      exit 65
    }
}

run_tests iphone 'iPhone' build/TestResults.xcresult
run_tests ipad 'iPad' build/TestResults-iPad.xcresult \
  -only-testing:PlayBoxPlusUITests

xcodebuild build \
  -project PlayBoxPlus.xcodeproj \
  -scheme PlayBoxPlus \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY=""

APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos \
  -maxdepth 1 -name '*.app' | head -n 1)
echo "App bundle: $APP_PATH"
test -n "$APP_PATH"
rm -rf build/Payload build/PlayBoxPlus-unsigned.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
(cd build && zip -qr PlayBoxPlus-unsigned.ipa Payload)
ls -lh build/PlayBoxPlus-unsigned.ipa

# Hand the IPA to whichever CI artifact directory is present.
for dir in "${BITRISE_DEPLOY_DIR:-}" "${AC_OUTPUT_DIR:-}"; do
  if [ -n "$dir" ]; then
    mkdir -p "$dir"
    cp build/PlayBoxPlus-unsigned.ipa "$dir/"
    echo "Copied IPA to $dir"
  fi
done
