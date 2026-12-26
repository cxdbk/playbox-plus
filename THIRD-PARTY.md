# Third-party components

## openhongguo (Hongguo source, v1.8.34+)

- Project: https://github.com/beilunyang/openhongguo
- Version: 0.4.2 (Swift Package, pinned in `project.yml`)
- License: Apache License 2.0 — full text in
  `LICENSE-openhongguo.txt`
- What it does here: anonymous-device Hongguo short-drama
  search, series/episode detail and playback resolution
  (including the CENC content key). The Swift wrapper is
  source; the core is the project's prebuilt
  `OpenhongguoCore.xcframework` from its GitHub release.
- Integration was approved by the user on 2026-12-26.

## Player kernels

- VLCKit (LGPL-2.1-or-later): https://code.videolan.org/videolan/VLCKit
- MPVKit / libmpv + FFmpeg (LGPL-3.0): https://github.com/mpvkit/MPVKit

## Download engine

- libtorrent-rasterbar (BSD-3-Clause), OpenSSL (Apache-2.0),
  Boost headers (BSL-1.0), built by
  `scripts/build-libtorrent-ios.sh`.
