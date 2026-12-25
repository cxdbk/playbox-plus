#!/usr/bin/env bash
# Build libtorrent-rasterbar + OpenSSL as a static iOS XCFramework.
#
# Produces:
#   Vendor/Libtorrent.xcframework   device arm64 + simulator arm64 slices,
#                                   libtorrent + libssl + libcrypto merged
#                                   into one static archive per slice
#   Vendor/boost-headers/boost/     Boost headers (libtorrent's public
#                                   headers include Boost.Asio etc., so the
#                                   app target needs them on its header
#                                   search path; see project.yml)
#
# Approach (verified against upstream docs and existing iOS pipelines,
# see docs/ENGINE_INTEGRATION.md):
#   - OpenSSL 3.2.1 cross-compiled static per slice with the upstream
#     ios64-xcrun / iossimulator-arm64-xcrun Configure targets.
#   - libtorrent 2.1.3 via CMake cross-compile (CMAKE_SYSTEM_NAME=iOS),
#     encryption=ON with OPENSSL_ROOT_DIR pointing at the static OpenSSL,
#     webtorrent=OFF (avoids the libdatachannel/WebRTC dependency tree),
#     i2p=OFF, deprecated-functions=ON (TORRENT_ABI_VERSION=2; the bridge
#     and project.yml define the matching macros).
#   - Boost is header-only for libtorrent >= 1.69 (Boost::headers target).
#     CMake >= 3.30 removed the FindBoost module, so this script generates
#     a minimal BoostConfig.cmake shim that exposes Boost::headers pointing
#     at the downloaded Boost header tree.
#
# Requirements: macOS, Xcode command line tools, cmake, curl, tar.
# Usage: ./scripts/build-libtorrent-ios.sh [output-dir]
# Env overrides: LIBTORRENT_VERSION, OPENSSL_VERSION, BOOST_VERSION
# (overriding a version skips its pinned sha256 check).
set -euo pipefail

LIBTORRENT_VERSION="${LIBTORRENT_VERSION:-2.1.3}"
OPENSSL_VERSION="${OPENSSL_VERSION:-3.2.1}"
BOOST_VERSION="${BOOST_VERSION:-1.86.0}"
DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-16.0}"

# Pinned sha256 for the default versions above.
LIBTORRENT_SHA256="de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6"
OPENSSL_SHA256="83c7329fe52c850677d75e5d0b0ca245309b97e8ecbcfdc1dfdc4ab9fac35b39"
BOOST_SHA256="2575e74ffc3ef1cd0babac2c1ee8bdb5782a0ee672b1912da40e5b4b591ca01f"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/Vendor}"
WORK_DIR="${BUILD_LIBTORRENT_WORK:-$ROOT_DIR/build-libtorrent}"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

log() { echo "[build-libtorrent] $*"; }
die() { echo "[build-libtorrent] ERROR: $*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "this script must run on macOS (got $(uname -s))"
for tool in xcodebuild xcrun cmake curl tar libtool shasum; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

mkdir -p "$OUT_DIR" "$WORK_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"

STAMP_FILE="$OUT_DIR/.libtorrent-build-stamp"
STAMP_VALUE="libtorrent=$LIBTORRENT_VERSION openssl=$OPENSSL_VERSION boost=$BOOST_VERSION deployment=$DEPLOYMENT_TARGET script=$(shasum -a 256 "$SCRIPT_DIR/build-libtorrent-ios.sh" | awk '{print $1}')"
if [ -d "$OUT_DIR/Libtorrent.xcframework" ] \
   && [ -d "$OUT_DIR/boost-headers/boost" ] \
   && [ -f "$STAMP_FILE" ] \
   && [ "$(cat "$STAMP_FILE")" = "$STAMP_VALUE" ]; then
  log "already built ($STAMP_VALUE); skipping"
  exit 0
fi

# --- Fetch + verify sources --------------------------------------------------

fetch() {
  # fetch <url> <dest-file> <expected-sha256-or-empty>
  local url="$1" dest="$2" sha="$3"
  if [ ! -f "$dest" ]; then
    log "downloading $url"
    curl -fL --retry 3 --retry-delay 5 -o "$dest.part" "$url" \
      || die "download failed: $url"
    mv "$dest.part" "$dest"
  fi
  if [ -n "$sha" ]; then
    local actual
    actual="$(shasum -a 256 "$dest" | awk '{print $1}')"
    [ "$actual" = "$sha" ] \
      || die "sha256 mismatch for $dest: got $actual, expected $sha"
    log "sha256 ok: $(basename "$dest")"
  else
    log "warning: no pinned sha256 for $(basename "$dest") (version overridden?)"
  fi
}

sha_for() {
  # sha_for <name> <version> <default-version> <pinned-sha>
  if [ "$2" = "$3" ]; then echo "$4"; else echo ""; fi
}

cd "$WORK_DIR"

LIBTORRENT_TARBALL="libtorrent-rasterbar-$LIBTORRENT_VERSION.tar.gz"
fetch "https://github.com/arvidn/libtorrent/releases/download/v$LIBTORRENT_VERSION/$LIBTORRENT_TARBALL" \
  "$LIBTORRENT_TARBALL" \
  "$(sha_for libtorrent "$LIBTORRENT_VERSION" 2.1.3 "$LIBTORRENT_SHA256")"
[ -d "libtorrent-rasterbar-$LIBTORRENT_VERSION" ] || tar xzf "$LIBTORRENT_TARBALL"
LIBTORRENT_SRC="$WORK_DIR/libtorrent-rasterbar-$LIBTORRENT_VERSION"

OPENSSL_TARBALL="openssl-$OPENSSL_VERSION.tar.gz"
fetch "https://www.openssl.org/source/$OPENSSL_TARBALL" \
  "$OPENSSL_TARBALL" \
  "$(sha_for openssl "$OPENSSL_VERSION" 3.2.1 "$OPENSSL_SHA256")"

BOOST_DIR_UNDERSCORE="${BOOST_VERSION//./_}"
BOOST_TARBALL="boost_$BOOST_DIR_UNDERSCORE.tar.gz"
fetch "https://archives.boost.io/release/$BOOST_VERSION/source/$BOOST_TARBALL" \
  "$BOOST_TARBALL" \
  "$(sha_for boost "$BOOST_VERSION" 1.86.0 "$BOOST_SHA256")"
# Only the header tree is needed.
[ -d "boost_$BOOST_DIR_UNDERSCORE/boost" ] \
  || tar xzf "$BOOST_TARBALL" "boost_$BOOST_DIR_UNDERSCORE/boost"
BOOST_INCLUDE_DIR="$WORK_DIR/boost_$BOOST_DIR_UNDERSCORE"
[ -f "$BOOST_INCLUDE_DIR/boost/version.hpp" ] \
  || die "Boost headers not found under $BOOST_INCLUDE_DIR"

# --- Boost CMake config shim -------------------------------------------------
# libtorrent only needs Boost::headers (Boost >= 1.69). CMake >= 3.30 has no
# FindBoost module, and a raw Boost source tree has no BoostConfig.cmake, so
# provide a minimal config package.
BOOST_SHIM_DIR="$WORK_DIR/boost-cmake-shim"
mkdir -p "$BOOST_SHIM_DIR"
BOOST_MAJOR="${BOOST_VERSION%%.*}"
BOOST_MINOR="$(echo "$BOOST_VERSION" | cut -d. -f2)"
cat > "$BOOST_SHIM_DIR/BoostConfig.cmake" <<EOF
# Generated by build-libtorrent-ios.sh: header-only Boost package shim.
set(Boost_FOUND TRUE)
set(Boost_VERSION "$BOOST_VERSION")
set(Boost_VERSION_STRING "$BOOST_VERSION")
set(Boost_MAJOR_VERSION "$BOOST_MAJOR")
set(Boost_MINOR_VERSION "$BOOST_MINOR")
set(Boost_INCLUDE_DIRS "$BOOST_INCLUDE_DIR")
set(Boost_INCLUDE_DIR "$BOOST_INCLUDE_DIR")
if(NOT TARGET Boost::headers)
  add_library(Boost::headers INTERFACE IMPORTED)
  set_target_properties(Boost::headers PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "$BOOST_INCLUDE_DIR")
endif()
if(NOT TARGET Boost::boost)
  add_library(Boost::boost INTERFACE IMPORTED)
  set_target_properties(Boost::boost PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "$BOOST_INCLUDE_DIR")
endif()
EOF
cat > "$BOOST_SHIM_DIR/BoostConfigVersion.cmake" <<EOF
set(PACKAGE_VERSION "$BOOST_VERSION")
if(PACKAGE_VERSION VERSION_LESS PACKAGE_FIND_VERSION)
  set(PACKAGE_VERSION_COMPATIBLE FALSE)
else()
  set(PACKAGE_VERSION_COMPATIBLE TRUE)
endif()
EOF

# --- Per-slice builds ----------------------------------------------------------

build_openssl() {
  # build_openssl <slice> <configure-target> <version-min-flag>
  local slice="$1" target="$2" min_flag="$3"
  local prefix="$WORK_DIR/openssl-$slice"
  if [ -f "$prefix/lib/libssl.a" ] && [ -f "$prefix/lib/libcrypto.a" ]; then
    log "OpenSSL $slice already built"
    return
  fi
  log "building OpenSSL $OPENSSL_VERSION ($slice, $target)"
  local src="$WORK_DIR/openssl-src-$slice"
  rm -rf "$src"
  mkdir -p "$src"
  tar xzf "$OPENSSL_TARBALL" -C "$src" --strip-components=1
  (
    cd "$src"
    ./Configure "$target" no-shared no-tests \
      --prefix="$prefix" --libdir=lib "$min_flag" \
      || die "OpenSSL Configure failed for $slice"
    make -j"$JOBS" || die "OpenSSL build failed for $slice"
    make install_sw >/dev/null || die "OpenSSL install failed for $slice"
  )
  [ -f "$prefix/lib/libssl.a" ] || die "libssl.a missing after OpenSSL $slice build"
}

build_libtorrent() {
  # build_libtorrent <slice> <sdk>
  local slice="$1" sdk="$2"
  local build_dir="$WORK_DIR/libtorrent-build-$slice"
  local openssl_prefix="$WORK_DIR/openssl-$slice"
  log "building libtorrent $LIBTORRENT_VERSION ($slice, $sdk)"
  cmake -S "$LIBTORRENT_SRC" -B "$build_dir" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sdk" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_STANDARD=17 \
    -DBUILD_SHARED_LIBS=OFF \
    -Dwebtorrent=OFF \
    -Di2p=OFF \
    -Dencryption=ON \
    -Ddeprecated-functions=ON \
    -Ddht=ON \
    -Dbuild_tests=OFF \
    -Dbuild_examples=OFF \
    -Dbuild_tools=OFF \
    -Dpython-bindings=OFF \
    -DOPENSSL_ROOT_DIR="$openssl_prefix" \
    -DOPENSSL_INCLUDE_DIR="$openssl_prefix/include" \
    -DOPENSSL_SSL_LIBRARY="$openssl_prefix/lib/libssl.a" \
    -DOPENSSL_CRYPTO_LIBRARY="$openssl_prefix/lib/libcrypto.a" \
    -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DCMAKE_FIND_ROOT_PATH="$openssl_prefix" \
    -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
    -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH \
    -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH \
    -DBoost_DIR="$BOOST_SHIM_DIR" \
    || die "libtorrent CMake configure failed for $slice"

  # Guard against CMake silently falling back to no-SSL: HTTPS trackers and
  # encrypted peer connections require the OpenSSL we just built.
  grep -q "OPENSSL_SSL_LIBRARY:FILEPATH=$openssl_prefix/lib/libssl.a" \
      "$build_dir/CMakeCache.txt" \
    || die "CMake did not pick up static OpenSSL for $slice (see $build_dir/CMakeCache.txt)"

  cmake --build "$build_dir" -j"$JOBS" \
    || die "libtorrent build failed for $slice"
  [ -f "$build_dir/libtorrent-rasterbar.a" ] \
    || die "libtorrent-rasterbar.a missing after $slice build"
}

merge_slice() {
  # merge_slice <slice>
  local slice="$1"
  local build_dir="$WORK_DIR/libtorrent-build-$slice"
  local openssl_prefix="$WORK_DIR/openssl-$slice"
  local merged="$WORK_DIR/merged-$slice"
  log "merging static archives ($slice)"
  rm -rf "$merged"
  mkdir -p "$merged/include"
  libtool -static -o "$merged/libtorrent-full.a" \
    "$build_dir/libtorrent-rasterbar.a" \
    "$openssl_prefix/lib/libssl.a" \
    "$openssl_prefix/lib/libcrypto.a" \
    || die "libtool merge failed for $slice"
  cp -R "$LIBTORRENT_SRC/include/libtorrent" "$merged/include/"
}

build_openssl device    ios64-xcrun               "-miphoneos-version-min=$DEPLOYMENT_TARGET"
build_openssl simulator iossimulator-arm64-xcrun  "-mios-simulator-version-min=$DEPLOYMENT_TARGET"

build_libtorrent device    iphoneos
build_libtorrent simulator iphonesimulator

merge_slice device
merge_slice simulator

# --- Package -------------------------------------------------------------------

log "creating XCFramework"
rm -rf "$OUT_DIR/Libtorrent.xcframework"
xcodebuild -create-xcframework \
  -library "$WORK_DIR/merged-device/libtorrent-full.a" \
  -headers "$WORK_DIR/merged-device/include" \
  -library "$WORK_DIR/merged-simulator/libtorrent-full.a" \
  -headers "$WORK_DIR/merged-simulator/include" \
  -output "$OUT_DIR/Libtorrent.xcframework" \
  || die "xcodebuild -create-xcframework failed"

log "copying Boost headers to $OUT_DIR/boost-headers"
rm -rf "$OUT_DIR/boost-headers"
mkdir -p "$OUT_DIR/boost-headers"
cp -R "$BOOST_INCLUDE_DIR/boost" "$OUT_DIR/boost-headers/"

mkdir -p "$OUT_DIR/licenses"
cp "$LIBTORRENT_SRC/LICENSE" "$OUT_DIR/licenses/libtorrent-LICENSE" 2>/dev/null || true
cp "$WORK_DIR/openssl-src-device/LICENSE.txt" "$OUT_DIR/licenses/openssl-LICENSE.txt" 2>/dev/null || true

echo "$STAMP_VALUE" > "$STAMP_FILE"
log "done: $OUT_DIR/Libtorrent.xcframework"
du -sh "$OUT_DIR/Libtorrent.xcframework" "$OUT_DIR/boost-headers" || true
