#!/usr/bin/env bash
# Shared unsigned-IPA pipeline for alternative macOS CIs
# (Bitrise / Appcircle). Mirrors .github/workflows/build-ipa.yml:
# libtorrent XCFramework -> XcodeGen -> iPhone tests -> iPad UI
# tests -> Release build (no signing) -> unsigned IPA.
# Core unit tests (except ThemeTests) block packaging.
# Theme/UI tests retry once and only warn (user rule
# 2026-12-29: flaky theme/UI must not waste a runner slot).
set -euo pipefail
cd "$(dirname "$0")/.."

command -v xcodegen >/dev/null 2>&1 || brew install xcodegen
bash scripts/build-libtorrent-ios.sh
xcodegen generate
mkdir -p build

run_tests() {
  local label="$1" pattern="$2" bundle="$3" blocking="$4"; shift 4
  local udid
  udid=$(xcrun simctl list devices available | grep -E "$pattern" | head -n 1 \
    | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/')
  echo "$label simulator UDID: $udid"
  if [ -z "$udid" ]; then
    if [ "$blocking" = "blocking" ]; then
      echo "No $label simulator available; failing (core tests must pass)."
      exit 1
    fi
    echo "WARNING: no $label simulator; skipping non-blocking UI tests."
    return 0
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
      if [ "$blocking" = "blocking" ]; then exit 65; fi
      echo "WARNING: $label UI/theme tests failed after retry; not blocking IPA."
      return 0
    }
}

run_tests iphone 'iPhone' build/TestResults.xcresult blocking \
  -only-testing:PlayBoxPlusTests \
  -skip-testing:PlayBoxPlusTests/ThemeTests
run_tests iphone-ui 'iPhone' build/TestResults-iPhoneUI.xcresult nonblocking \
  -only-testing:PlayBoxPlusUITests \
  -only-testing:PlayBoxPlusTests/ThemeTests \
  -retry-tests-on-failure -test-iterations 2
run_tests ipad 'iPad' build/TestResults-iPad.xcresult nonblocking \
  -only-testing:PlayBoxPlusUITests \
  -retry-tests-on-failure -test-iterations 2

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
# Identity entitlements (application-identifier) via
# ldid fake-sign; without them TrollStore installs an
# identity-less app and iOS refuses the folder picker's
# in-place grant. See docs/MOUNT-ENTITLEMENTS-20261230.md.
bash scripts/fake-sign-app.sh build/Payload/PlayBoxPlus.app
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
