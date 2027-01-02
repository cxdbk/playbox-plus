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
  echo "::error::ERROR: application-identifier missing from" \
       "fake-signed binary; refusing to package" >&2
  exit 1
}
echo "$DUMPED" | grep -q "keychain-access-groups" || {
  echo "::error::keychain-access-groups missing (245 mount set)" >&2; exit 1; }
echo "$DUMPED" | grep -q "group.$BUNDLE_ID" || {
  echo "::error::application-groups missing (245 mount set)" >&2; exit 1; }
echo "Fake-sign OK: 245 mount entitlement set embedded"

# Gate: no strong import of Swift runtime symbols the
# iOS 16 runtime does not export. Xcode 27 emits
# swift_initEnumMetadataSingleCase for single-case
# enum metadata; iOS 16.4.1 dyld kills the app
# pre-main (white-screen flash) while iOS 27 runs
# fine (1.8.251/252 iPad). Use a struct route instead
# of a single-case enum.
if nm -u "$EXE_PATH" 2>/dev/null | grep -q \
  "swift_initEnumMetadataSingleCase"; then
  echo "::error::ERROR: binary strongly imports" \
       "swift_initEnumMetadataSingleCase (missing" \
       "on iOS 16); refusing to package" >&2
  exit 1
fi
echo "iOS 16 runtime symbol gate OK"

# Gate: static FFmpeg https/tls protocol must be in
# the exe. 1.8.272 weak-link ordering dead-stripped
# gnutls + ff_https_protocol; every https VR/mpv open
# then failed Protocol not found (1.8.284 device log)
# while local files played. Fail packaging instead.
# (no grep -q: pipefail + SIGPIPE false-fails)
if ! strings "$EXE_PATH" | grep -c \
  "https or dtls protocol not found" >/dev/null; then
  echo "::error::ERROR: FFmpeg https/tls protocol missing" \
       "from exe (gnutls dead-stripped); refusing" \
       "to package" >&2
  exit 1
fi
echo "FFmpeg https protocol gate OK"

# Strip embedded MPVKit stub frameworks: MPVKit is
# statically linked into the main executable (the
# only @rpath load command is VLCKit), so the tiny
# stub .framework bundles Xcode embeds are never
# loaded. They only add TrollStore signing / dyld
# validation surface on iPadOS 16.4.1 (launch
# flash-crash while iPhone iOS 27 runs). Remove
# every embedded framework except VLCKit, and fail
# packaging if the main executable ever gains
# another @rpath load that would need one.
if [ -d "$APP_PATH/Frameworks" ]; then
  for FW in "$APP_PATH"/Frameworks/*.framework; do
    [ -d "$FW" ] || continue
    FW_NAME=$(basename "$FW" .framework)
    if [ "$FW_NAME" != "VLCKit" ]; then
      echo "Stripping unloaded stub framework $FW_NAME"
      rm -rf "$FW"
    fi
  done
fi
python3 - "$EXE_PATH" <<'PY'
import struct, sys
d = open(sys.argv[1], "rb").read()
ncmds, = struct.unpack("<I", d[16:20])
off = 32
rpath_loads = []
weak_vlc = False
for _ in range(min(ncmds, 300)):
    cmd, size = struct.unpack("<II", d[off:off + 8])
    if size < 8:
        break
    if cmd in (0xc, 0x80000018, 0x18):
        noff, = struct.unpack("<I", d[off + 8:off + 12])
        name = d[off + noff:off + size].split(b"\0")[0].decode()
        if name.startswith("@rpath/"):
            rpath_loads.append(name)
            if "VLCKit" in name and cmd == 0x80000018:
                weak_vlc = True
    off += size
print("@rpath loads:", rpath_loads, "weak VLCKit:", weak_vlc)
others = [n for n in rpath_loads if "VLCKit" not in n]
if others:
    print(f"ERROR: unexpected @rpath loads {others}; "
          "stub stripping would break launch",
          file=sys.stderr)
    sys.exit(1)
if not weak_vlc:
    print("::warning::VLCKit is not weak-linked; "
          "iPadOS 16 dyld failure would kill launch")
PY

# Gate+fix: MPVKit frameworks ship LC_BUILD_VERSION
# minos=100.0 (placeholder). iOS 27 tolerates it,
# iPadOS 16.4.1 dyld refuses to load them and the
# app dies pre-main under TrollStore (iPad闪退
# while iPhone runs). Patch every embedded
# framework to minos 16.0, fix its Info.plist
# MinimumOSVersion, re-fake-sign it, then verify
# no Mach-O in the bundle requires >16.0.
if [ -d "$APP_PATH/Frameworks" ]; then
  for FW in "$APP_PATH"/Frameworks/*.framework; do
    [ -d "$FW" ] || continue
    FW_NAME=$(basename "$FW" .framework)
    FW_BIN="$FW/$FW_NAME"
    [ -f "$FW_BIN" ] || continue
    # Patch LC_BUILD_VERSION minos in place with
    # python (vtool refuses some fat MPVKit
    # binaries; CI319 packaging exit 1).
    # Only re-sign a framework whose minos was
    # actually patched. The old script ldid-signed
    # EVERY framework (python exited 0 either way),
    # including VLCKit, whose shipped binary has no
    # LC_CODE_SIGNATURE; adding one changed the
    # exact binary that launched fine on iPadOS 16
    # in every earlier build.
    if python3 - "$FW_BIN" <<'PYEOF'
import struct, sys
p = sys.argv[1]
data = bytearray(open(p, "rb").read())
offsets = [0]
if data[:4] == bytes.fromhex("cafebabe"):
    n, = struct.unpack(">I", data[4:8])
    offsets = []
    for i in range(n):
        o, = struct.unpack(">I", data[16 + i * 20:20 + i * 20])
        offsets.append(o)
patched = False
for off0 in offsets:
    if len(data) < off0 + 32:
        continue
    magic, = struct.unpack("<I", data[off0:off0 + 4])
    if magic != 0xfeedfacf:
        continue
    ncmds, = struct.unpack("<I", data[off0 + 16:off0 + 20])
    off = off0 + 32
    for _ in range(min(ncmds, 300)):
        if off + 8 > len(data):
            break
        cmd, size = struct.unpack("<II", data[off:off + 8])
        if size < 8:
            break
        if cmd == 0x32 and off + 16 <= len(data):
            minos, = struct.unpack("<I", data[off + 12:off + 16])
            if (minos >> 16) > 16:
                struct.pack_into("<I", data, off + 12, 16 << 16)
                patched = True
        off += size
if patched:
    open(p, "wb").write(data)
    print("patched")
    sys.exit(0)
sys.exit(3)
PYEOF
    then
      echo "Patched $FW_NAME minos -> 16.0"
      ldid -S "$FW_BIN" || echo "::warning::ldid re-sign $FW_NAME failed"
    fi
    if [ -f "$FW/Info.plist" ]; then
      python3 - "$FW/Info.plist" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    d = plistlib.load(f)
if str(d.get("MinimumOSVersion", "")) == "100.0":
    d["MinimumOSVersion"] = "16.0"
    with open(p, "wb") as f:
        plistlib.dump(d, f)
PY
    fi
  done
fi
python3 - "$APP_PATH" <<'PY'
import os, struct, sys
base = sys.argv[1]
bad = []
paths = []
for root, _dirs, files in os.walk(base):
    for name in files:
        paths.append(os.path.join(root, name))
for p in paths:
    try:
        with open(p, "rb") as f:
            d = f.read(65536)
    except OSError:
        continue
    off0 = 0
    if d[:4] == bytes.fromhex("cafebabe"):
        if len(d) < 20:
            continue
        off0, = struct.unpack(">I", d[16:20])
    if len(d) < off0 + 32:
        continue
    magic, = struct.unpack("<I", d[off0:off0 + 4])
    if magic != 0xfeedfacf:
        continue
    ncmds, = struct.unpack("<I", d[off0 + 16:off0 + 20])
    off = off0 + 32
    for _ in range(min(ncmds, 300)):
        if off + 8 > len(d):
            break
        cmd, size = struct.unpack("<II", d[off:off + 8])
        if size < 8:
            break
        if cmd == 0x32 and off + 16 <= len(d):
            minos, = struct.unpack("<I", d[off + 12:off + 16])
            if (minos >> 16) > 16:
                bad.append((p, minos >> 16))
        off += size
if bad:
    for p, v in bad:
        print(f"ERROR: {p} requires iOS {v}.0 > 16.0",
              file=sys.stderr)
    sys.exit(1)
print("Mach-O minos gate OK: all <= iOS 16.0")
PY
