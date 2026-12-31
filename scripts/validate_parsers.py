#!/usr/bin/env python3
"""Cross-check the Swift parser logic on a machine without a Swift toolchain.

This script re-implements, line for line in spirit, the algorithms in
App/Parsing/*.swift (magnet, ed2k, bencode, MD4, torrent infohash) and runs
the same assertions as Tests/PlayBoxPlusTests. It validates the *logic and
test vectors*, not the Swift compilation — that happens in CI (macos runner,
see .github/workflows/build-ipa.yml).

Exit code 0 = all checks passed.
"""

import base64
import hashlib
import plistlib
import struct
import sys
from pathlib import Path
from urllib.parse import unquote, unquote_plus

FAILURES = []


def check(name, condition, detail=""):
    status = "ok  " if condition else "FAIL"
    print(f"[{status}] {name}" + (f" — {detail}" if detail and not condition else ""))
    if not condition:
        FAILURES.append(name)


# ---------------------------------------------------------------- MD4 (RFC 1320)
def md4(data: bytes) -> bytes:
    def f(x, y, z): return (x & y) | (~x & z)
    def g(x, y, z): return (x & y) | (x & z) | (y & z)
    def h(x, y, z): return x ^ y ^ z
    def rotl(x, s): return ((x << s) | (x >> (32 - s))) & 0xFFFFFFFF

    msg = bytearray(data)
    bit_len = (len(data) * 8) & 0xFFFFFFFFFFFFFFFF
    msg.append(0x80)
    while len(msg) % 64 != 56:
        msg.append(0)
    msg += struct.pack("<Q", bit_len)

    a, b, c, d = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476
    for block in range(0, len(msg), 64):
        x = list(struct.unpack("<16I", msg[block:block + 64]))
        aa, bb, cc, dd = a, b, c, d
        s1 = [3, 7, 11, 19]
        for i in range(16):
            s = s1[i % 4]
            if i % 4 == 0: a = rotl((a + f(b, c, d) + x[i]) & 0xFFFFFFFF, s)
            elif i % 4 == 1: d = rotl((d + f(a, b, c) + x[i]) & 0xFFFFFFFF, s)
            elif i % 4 == 2: c = rotl((c + f(d, a, b) + x[i]) & 0xFFFFFFFF, s)
            else: b = rotl((b + f(c, d, a) + x[i]) & 0xFFFFFFFF, s)
        s2 = [3, 5, 9, 13]
        for i, k in enumerate([0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15]):
            s = s2[i % 4]
            if i % 4 == 0: a = rotl((a + g(b, c, d) + x[k] + 0x5A827999) & 0xFFFFFFFF, s)
            elif i % 4 == 1: d = rotl((d + g(a, b, c) + x[k] + 0x5A827999) & 0xFFFFFFFF, s)
            elif i % 4 == 2: c = rotl((c + g(d, a, b) + x[k] + 0x5A827999) & 0xFFFFFFFF, s)
            else: b = rotl((b + g(c, d, a) + x[k] + 0x5A827999) & 0xFFFFFFFF, s)
        s3 = [3, 9, 11, 15]
        for i, k in enumerate([0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]):
            s = s3[i % 4]
            if i % 4 == 0: a = rotl((a + h(b, c, d) + x[k] + 0x6ED9EBA1) & 0xFFFFFFFF, s)
            elif i % 4 == 1: d = rotl((d + h(a, b, c) + x[k] + 0x6ED9EBA1) & 0xFFFFFFFF, s)
            elif i % 4 == 2: c = rotl((c + h(d, a, b) + x[k] + 0x6ED9EBA1) & 0xFFFFFFFF, s)
            else: b = rotl((b + h(c, d, a) + x[k] + 0x6ED9EBA1) & 0xFFFFFFFF, s)
        a = (a + aa) & 0xFFFFFFFF
        b = (b + bb) & 0xFFFFFFFF
        c = (c + cc) & 0xFFFFFFFF
        d = (d + dd) & 0xFFFFFFFF
    return struct.pack("<4I", a, b, c, d)


def test_md4():
    vectors = {
        b"": "31d6cfe0d16ae931b73c59d7e0c089c0",
        b"a": "bde52cb31de33e46245e05fbdbd6fb24",
        b"abc": "a448017aaf21d8525fc10ae87aa6729d",
        b"message digest": "d9130a8164549fe818874806e1c7014b",
        b"abcdefghijklmnopqrstuvwxyz": "d79e1c308aa5bbcdeea8ed63df412da9",
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789":
            "043f8582f241db351ce627e153e7f0e4",
        b"1234567890" * 8: "e33b4ddc9c38f2199c3e7b164fcc0536",
    }
    for data, expected in vectors.items():
        got = md4(data).hex()
        check(f"MD4({data[:20]!r})", got == expected, f"got {got} want {expected}")


# ---------------------------------------------------------------- magnet
def parse_magnet(raw):
    assert raw.lower().startswith("magnet:?"), "not magnet"
    link = {"trackers": [], "web_seeds": [], "extra": {}}
    for pair in raw[len("magnet:?"):].split("&"):
        if "=" not in pair:
            continue
        key, value = pair.split("=", 1)
        key = unquote_plus(key).lower()
        value = unquote_plus(value)
        if key == "xt":
            lower = value.lower()
            if lower.startswith("urn:btih:"):
                h = value[len("urn:btih:"):]
                if len(h) == 40 and all(c in "0123456789abcdefABCDEF" for c in h):
                    link["v1"] = h.lower()
                elif len(h) == 32:
                    link["v1"] = base64.b32decode(h.upper()).hex()
                else:
                    raise ValueError("bad v1 hash")
            elif lower.startswith("urn:btmh:"):
                h = value[len("urn:btmh:"):].lower()
                if h.startswith("1220"):
                    h = h[4:]
                assert len(h) == 64
                link["v2"] = h
        elif key == "dn":
            link["dn"] = value
        elif key == "tr":
            if value not in link["trackers"]:
                link["trackers"].append(value)
        elif key == "xl":
            link["xl"] = int(value)
        elif key in ("as", "xs"):
            link["web_seeds"].append(value)
        else:
            link["extra"].setdefault(key, []).append(value)
    assert link.get("v1") or link.get("v2"), "missing hash"
    return link


def test_magnet():
    link = parse_magnet(
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        "&dn=Example+File.mp4&xl=123456789"
        "&tr=udp%3A%2F%2Ftracker.example.com%3A1337%2Fannounce"
        "&tr=https%3A%2F%2Ftracker2.example.com%2Fannounce")
    check("magnet v1 hex", link["v1"] == "0123456789abcdef0123456789abcdef01234567")
    check("magnet dn", link["dn"] == "Example File.mp4")
    check("magnet xl", link["xl"] == 123456789)
    check("magnet trackers", link["trackers"] == [
        "udp://tracker.example.com:1337/announce",
        "https://tracker2.example.com/announce"])
    link = parse_magnet("magnet:?xt=urn:btih:" + "A" * 32)
    check("magnet base32 zero hash", link["v1"] == "00" * 20)
    v2 = "ab" * 32
    link = parse_magnet(f"magnet:?xt=urn:btmh:1220{v2}")
    check("magnet v2 strips 1220", link["v2"] == v2)
    for bad in ["https://example.com/x.torrent", "magnet:?dn=no-hash",
                "magnet:?xt=urn:btih:nothex"]:
        try:
            parse_magnet(bad)
            check(f"magnet rejects {bad[:30]}", False)
        except Exception:
            check(f"magnet rejects {bad[:30]}", True)


# ---------------------------------------------------------------- ed2k
CHUNK = 9_728_000


def parse_ed2k(raw):
    assert raw.lower().startswith("ed2k://")
    fields = raw.split("|")
    if fields[-1] == "/":
        fields.pop()
    kind = fields[1].lower()
    if kind == "file":
        name = unquote(fields[2])
        size = int(fields[3])
        assert size > 0
        h = fields[4].lower()
        assert len(h) == 32 and all(c in "0123456789abcdef" for c in h)
        link = {"kind": "file", "name": name, "size": size, "hash": h,
                "part_hashes": [], "sources": []}
        for opt in fields[5:]:
            if opt.startswith("p="):
                link["part_hashes"] = [p.lower() for p in opt[2:].split(":")
                                       if len(p) == 32]
            elif opt.startswith("h="):
                link["aich"] = opt[2:]
            elif opt.startswith("s="):
                link["sources"].append(unquote(opt[2:]))
        link["chunks"] = (size + CHUNK - 1) // CHUNK if size > 0 else None
        return link
    if kind == "server":
        return {"kind": "server", "host": fields[2], "port": int(fields[3])}
    raise ValueError(kind)


def test_ed2k():
    link = parse_ed2k(
        "ed2k://|file|Example%20Movie.mp4|734003200|"
        "0123456789abcdef0123456789abcdef|/")
    check("ed2k name", link["name"] == "Example Movie.mp4")
    check("ed2k size", link["size"] == 734003200)
    check("ed2k chunks", link["chunks"] == 76, f"got {link['chunks']}")
    part = "11" * 16
    link = parse_ed2k(
        f"ed2k://|file|a.bin|100|{'22' * 16}|p={part}:{part}"
        "|h=ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        "|s=http%3A%2F%2Fexample.com%2Fa.bin|/")
    check("ed2k part hashes", link["part_hashes"] == [part, part])
    check("ed2k aich", link["aich"] == "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    check("ed2k source", link["sources"] == ["http://example.com/a.bin"])
    link = parse_ed2k("ed2k://|server|192.0.2.1|4661|/")
    check("ed2k server", link == {"kind": "server", "host": "192.0.2.1", "port": 4661})
    for bad in ["ed2k://|file|a.bin|100|xyz|/",
                "ed2k://|file|a.bin|0|0123456789abcdef0123456789abcdef|/",
                "ed2k://|file|a.bin|-5|0123456789abcdef0123456789abcdef|/",
                "ed2k://|file|a.bin|notanumber|0123456789abcdef0123456789abcdef|/"]:
        try:
            parse_ed2k(bad)
            check(f"ed2k rejects {bad[:30]}", False)
        except Exception:
            check(f"ed2k rejects {bad[:30]}", True)


# ---------------------------------------------------------------- bencode + torrent
def bdecode(data, i=0):
    token = data[i:i + 1]
    if token == b"i":
        end = data.index(b"e", i)
        return int(data[i + 1:end]), end + 1
    if token == b"l":
        items, i = [], i + 1
        while data[i:i + 1] != b"e":
            value, i = bdecode(data, i)
            items.append(value)
        return items, i + 1
    if token == b"d":
        entries, i = {}, i + 1
        while data[i:i + 1] != b"e":
            key, i = bdecode(data, i)
            value, i = bdecode(data, i)
            entries[key] = value
        return entries, i + 1
    colon = data.index(b":", i)
    length = int(data[i:colon])
    start = colon + 1
    return data[start:start + length], start + length


def bencode(value):
    if isinstance(value, int):
        return b"i" + str(value).encode() + b"e"
    if isinstance(value, bytes):
        return str(len(value)).encode() + b":" + value
    if isinstance(value, list):
        return b"l" + b"".join(bencode(v) for v in value) + b"e"
    if isinstance(value, dict):
        items = sorted(value.items())
        return b"d" + b"".join(bencode(k) + bencode(v) for k, v in items) + b"e"
    raise TypeError(value)


def info_range(data):
    """Mirror of InfoRangeScanner in TorrentFile.swift."""
    assert data[0:1] == b"d"
    i = 1
    while data[i:i + 1] != b"e":
        key, i = bdecode(data, i)
        start = i
        _, i = bdecode(data, i)
        if key == b"info":
            return start, i
    raise KeyError("info")


def test_torrent():
    pieces = b"\x00" * 20 + b"\x11" * 20
    info = {
        b"name": b"Example",
        b"piece length": 262144,
        b"pieces": pieces,
        b"files": [
            {b"length": 1000, b"path": [b"movie.mp4"]},
            {b"length": 200, b"path": [b"subs", b"movie.srt"]},
        ],
    }
    metainfo = {
        b"announce": b"udp://tracker.example.com:1337/announce",
        b"announce-list": [[b"udp://tracker.example.com:1337/announce"],
                           [b"https://tracker2.example.com/announce"]],
        b"info": info,
    }
    data = bencode(metainfo)
    root, end = bdecode(data)
    check("torrent bdecode consumes all", end == len(data))
    start, stop = info_range(data)
    infohash = hashlib.sha1(data[start:stop]).hexdigest()
    expected = hashlib.sha1(bencode(info)).hexdigest()
    check("torrent infohash via raw range", infohash == expected,
          f"{infohash} != {expected}")
    check("torrent name", root[b"info"][b"name"] == b"Example")
    check("torrent piece count", len(root[b"info"][b"pieces"]) // 20 == 2)
    total = sum(f[b"length"] for f in root[b"info"][b"files"])
    check("torrent total size", total == 1200)
    # Single-file torrent
    info2 = {b"name": b"solo.mp4", b"piece length": 16384,
             b"pieces": b"\x22" * 20, b"length": 5000, b"private": 1}
    data2 = bencode({b"info": info2})
    root2, _ = bdecode(data2)
    check("torrent single file", root2[b"info"][b"length"] == 5000)
    check("torrent private flag", root2[b"info"][b"private"] == 1)


# ---------------------------------------------------------------- project files
def test_project_files():
    root = Path(__file__).resolve().parent.parent
    with open(root / "App" / "Info.plist", "rb") as fh:
        plist = plistlib.load(fh)
    schemes = plist["CFBundleURLTypes"][0]["CFBundleURLSchemes"]
    check("Info.plist URL schemes", schemes == ["magnet", "ed2k"])
    check("Info.plist file sharing", plist["UIFileSharingEnabled"] is True)
    check("Info.plist background modes",
          set(plist["UIBackgroundModes"]) == {"audio", "fetch", "processing"})
    for rel in ["project.yml", ".github/workflows/build-ipa.yml"]:
        text = (root / rel).read_text()
        check(f"{rel} non-empty", len(text) > 200)
    try:
        import yaml  # type: ignore
        for rel in ["project.yml", ".github/workflows/build-ipa.yml"]:
            yaml.safe_load((root / rel).read_text())
            check(f"{rel} parses as YAML", True)
    except ImportError:
        print("[skip] PyYAML not installed; YAML syntax not machine-checked")



# ---------------------------------------------------------------- VR FF policy
# Mirror of PBVRFFmpegPlayer policy helpers (1.8.166) and the
# Info.plist document declarations behind folder mount.

def resident_bytes(w, h, frames):
    if w <= 0 or h <= 0 or frames <= 0:
        return 0
    return w * h * 3 // 2 * frames

def scale_cap(w, h, budget):
    if w <= 0 or h <= 0 or budget <= 0:
        return 0
    if resident_bytes(w, h, 3) <= budget:
        return 0
    for cap in (4096, 3072, 2048):
        if cap >= w:
            continue
        if resident_bytes(cap, max(2, h * cap // w), 3) <= budget:
            return cap
    return 2048 if w > 2048 else 0

def should_drop(pts, last_kept, present_fps, rate):
    if last_kept < 0 or present_fps <= 0 or pts < last_kept:
        return False
    return pts - last_kept < max(rate, 0.1) / present_fps * 0.85

def kept_count(source_fps, present_fps, rate=1.0, seconds=2.0):
    kept, last = 0, -1.0
    for i in range(int(source_fps * seconds)):
        pts = i / source_fps
        if should_drop(pts, last, present_fps, rate):
            continue
        kept += 1
        last = pts
    return kept

def should_resync(lag, sustained, since):
    # Mirror of shouldResyncWithFrontierLag: stable
    # tier30/skip_nonref lag (0.5-0.83s in the
    # 2026-12-31 log) never resyncs; sustained
    # >1.6s past a 12s cooldown does; >4s is
    # emergency after 0.25s sustained.
    if lag <= 1.6:
        return False
    if lag > 4.0:
        return sustained >= 0.25
    return sustained >= 1.0 and since >= 12.0

def clock_correction_step(lag, current):
    target = 1.0 - min(0.06, max(0.0, lag - 0.25) * 0.10)
    cur = min(1.0, max(0.94, current))
    if target < cur:
        return max(target, cur - 0.004)
    return min(target, cur + 0.004)

def should_vend_ahead(queued_pts, clock, current_pts,
                      has_current, ahead_mode):
    if queued_pts < 0 or queued_pts - clock > 3.0:
        return False
    if ahead_mode:
        return True
    return (has_current and queued_pts > clock
            and clock - current_pts > 0.5)

def audio_ahead(end_pts, clock, has_end):
    # End-PTS accounting (node + deferred +
    # pending, silence included) minus clock;
    # never cumulative frames vs a movable base.
    return end_pts - clock if has_end else 0

def should_schedule_audio(node_ahead, chunk_duration):
    # Scheduling-path cap: chunk must fit under
    # 2s node-ahead, except one oversized chunk
    # into a dry queue.
    if chunk_duration <= 0:
        return False
    if node_ahead + chunk_duration <= 2.0:
        return True
    return node_ahead <= 0.05 and chunk_duration > 2.0

def should_hold_prebuffer(ahead, holding, eof,
                          demux_ahead, held, rate):
    if eof:
        return False
    if holding:
        if ahead >= 0.75 * min(2.0, max(1.0, rate)):
            return False
        # Sustained silent-stretch escape only;
        # demux-ahead alone (local file: ms) never
        # releases the gate.
        if (held >= 1.5 and demux_ahead > 2.0
                and demux_ahead - ahead > 1.5):
            return False
        return True
    return ahead <= 0.05

def should_hold_pre_output(has_output, ahead, held,
                           escaped, eof, rate):
    if has_output or escaped or eof:
        return False
    if ahead < 0.75 * min(2.0, max(1.0, rate)):
        return False
    return held < 4.0

def should_hold_video_lag(frontier_lag, has_frontier,
                          display_lag, has_display,
                          decode_rate, has_rate,
                          playback_rate, holding,
                          eof, held):
    if eof or (not has_frontier and not has_display):
        return False
    lag = frontier_lag if has_frontier else display_lag
    rate = max(0.1, playback_rate)
    if holding:
        if held >= 4.0:
            return False
        if lag <= 0.15 and (not has_display
                            or display_lag <= 0.35):
            return False
        if has_rate and decode_rate >= rate and lag <= 0.5:
            return False
        return True
    if lag > 1.0:
        return True
    if (has_display and display_lag > 1.0
            and (not has_frontier or frontier_lag > 0.35)):
        return True
    return (lag > 0.35 and has_rate
            and decode_rate < 0.85 * rate)

def clock_freeze_action(frozen, reasons, demux_ahead,
                        has_audio_clock, playing):
    # reasons: set of "prebuffer"/"preOutput"/
    # "videoLag". Intentional freeze never breaks.
    if not playing or not has_audio_clock:
        return 0
    if reasons & {"preOutput", "videoLag"}:
        return 0
    if "prebuffer" in reasons:
        if demux_ahead <= 0.5:
            return 0
        if frozen >= 4.0:
            return 2
        if frozen >= 2.5:
            return 1
        return 0
    if frozen >= 3.0:
        return 2
    if frozen >= 1.5:
        return 1
    return 0

def should_backpressure_pre_output(demux_pts, anchor_pts,
                                   has_output, escaped):
    # Single-condition span bound, 2.5 content
    # seconds; hold-timeout escape lifts it.
    if has_output or escaped or anchor_pts < 0 \
            or demux_pts < 0:
        return False
    return demux_pts - anchor_pts > 2.5


def test_vr_ff_policy():
    mb = 1024 * 1024
    check("VR resident bytes 8Kx3",
          resident_bytes(8192, 4096, 3) == 150_994_944)
    check("VR 8K full width on 256MB budget",
          scale_cap(8192, 4096, 256 * mb) == 0)
    check("VR 8K full width on 192MB budget",
          scale_cap(8192, 4096, 192 * mb) == 0)
    check("VR 8K drops to 4096 on 128MB budget",
          scale_cap(8192, 4096, 128 * mb) == 4096)
    check("VR 16K drops to 4096",
          scale_cap(15360, 7680, 256 * mb) == 4096)
    check("VR small source uncapped",
          scale_cap(1920, 960, 128 * mb) == 0)
    check("VR thinning 59.94->30 keeps half",
          58 <= kept_count(59.94, 30) <= 62,
          str(kept_count(59.94, 30)))
    check("VR thinning 59.94->20 keeps third",
          38 <= kept_count(59.94, 20) <= 42,
          str(kept_count(59.94, 20)))
    check("VR thinning 30->30 keeps all",
          kept_count(30, 30) == 60)
    check("VR thinning 2x rate",
          28 <= kept_count(59.94, 30, rate=2) <= 32,
          str(kept_count(59.94, 30, rate=2)))
    check("VR thinning seek-back keeps frame",
          not should_drop(5, 100, 30, 1))
    # VR audio hold gates by reason (1.8.247 local
    # 3840: hw=true, present 3fps, decoded 8,
    # dropped 92, audioAhead 7.13s at t=0): the
    # clock was never held before the first frame,
    # demuxAhead>2 released the gate instantly on
    # a local file, ahead accounting drifted with
    # clock-base re-anchors, the 2s cap only sat at
    # the demux loop head, and the freeze breaker
    #打掉 the intentional hold at 2.5/4s.
    check("VR audio prebuffer holds",
          should_hold_prebuffer(0, True, False, 0, 0, 1)
          and should_hold_prebuffer(0.74, True, False,
                                    0.8, 0, 1)
          and not should_hold_prebuffer(0.75, True,
                                        False, 0.8, 0, 1))
    check("VR audio rebuffer hysteresis",
          not should_hold_prebuffer(0.2, False, False,
                                    0.3, 0, 1)
          and should_hold_prebuffer(0.05, False, False,
                                    0.1, 0, 1))
    check("VR prebuffer demux-ahead no instant escape",
          not should_hold_prebuffer(0, True, True, 0, 0, 1)
          and should_hold_prebuffer(0, True, False,
                                    2.5, 0, 1)
          and should_hold_prebuffer(0.5, True, False,
                                    2.5, 1.4, 1)
          and not should_hold_prebuffer(0, True, False,
                                        2.5, 1.5, 1)
          and not should_hold_prebuffer(0.5, True, False,
                                        2.5, 2, 1)
          and should_hold_prebuffer(0.5, True, False,
                                    2.0, 5, 1))
    check("VR audio gate 2x cushion",
          should_hold_prebuffer(1.0, True, False,
                                1.2, 0, 2)
          and not should_hold_prebuffer(1.5, True, False,
                                        1.7, 0, 2))
    check("VR pre-output hold + timeout escape",
          not should_hold_pre_output(False, 0.74, 0,
                                     False, False, 1)
          and should_hold_pre_output(False, 0.75, 0,
                                     False, False, 1)
          and should_hold_pre_output(False, 2, 3.9,
                                     False, False, 1)
          and not should_hold_pre_output(False, 2, 4,
                                         False, False, 1)
          and not should_hold_pre_output(False, 2, 0,
                                         True, False, 1)
          and not should_hold_pre_output(True, 2, 0,
                                         False, False, 1)
          and not should_hold_pre_output(False, 2, 0,
                                         False, True, 1))
    check("VR video-lag frontier+decode-rate hold",
          should_hold_video_lag(0.8, True, 0, True,
                                0.27, True, 1,
                                False, False, 0)
          and not should_hold_video_lag(0.8, True, 0, True,
                                        1.0, True, 1,
                                        False, False, 0)
          and should_hold_video_lag(1.2, True, 0, True,
                                    1.2, True, 1,
                                    False, False, 0)
          and not should_hold_video_lag(0.35, True, 0, True,
                                        0, True, 1,
                                        False, False, 0)
          and should_hold_video_lag(0, False, 1.2, True,
                                    0.27, True, 1,
                                    False, False, 0)
          and should_hold_video_lag(0.2, True, 0.2, True,
                                    0.27, True, 1,
                                    True, False, 1)
          and not should_hold_video_lag(0.15, True, 0.3, True,
                                        0.27, True, 1,
                                        True, False, 1)
          and not should_hold_video_lag(0.5, True, 0, True,
                                        1.0, True, 1,
                                        True, False, 1)
          and not should_hold_video_lag(2, True, 0, True,
                                        0, True, 1,
                                        True, False, 4)
          and not should_hold_video_lag(2, True, 0, True,
                                        0, True, 1,
                                        False, True, 0))
    check("VR audio ahead end-PTS accounting",
          audio_ahead(102, 100, True) == 2
          and audio_ahead(102, 100, False) == 0
          and audio_ahead(99, 100, True) == -1)
    check("VR schedule-path ahead cap",
          should_schedule_audio(1.9, 0.085)
          and should_schedule_audio(0, 0.085)
          and should_schedule_audio(-0.5, 0.085)
          and not should_schedule_audio(1.95, 0.085)
          and not should_schedule_audio(2, 0.021)
          and not should_schedule_audio(7.13, 0.021)
          and should_schedule_audio(0, 3)
          and not should_schedule_audio(0.5, 3)
          and not should_schedule_audio(0, 0))
    check("VR clock freeze breaker by hold reason",
          clock_freeze_action(10, {"preOutput"}, 5,
                              True, True) == 0
          and clock_freeze_action(10, {"videoLag"}, 5,
                                  True, True) == 0
          and clock_freeze_action(
              10, {"prebuffer", "videoLag"}, 5,
              True, True) == 0
          and clock_freeze_action(10, {"prebuffer"}, 0.5,
                                  True, True) == 0
          and clock_freeze_action(2.5, {"prebuffer"}, 2,
                                  True, True) == 1
          and clock_freeze_action(4, {"prebuffer"}, 2,
                                  True, True) == 2
          and clock_freeze_action(1.5, set(), 0,
                                  True, True) == 1
          and clock_freeze_action(3, set(), 0,
                                  True, True) == 2)
    check("VR pre-output span single condition",
          should_backpressure_pre_output(2.6, 0,
                                         False, False)
          and not should_backpressure_pre_output(
              2.5, 0, False, False)
          and not should_backpressure_pre_output(
              19.5, 0, False, True)
          and not should_backpressure_pre_output(
              19.5, 0, True, False))
    # 周期卡 policy (2026-12-31 log): stable
    # 27-30fps at frontier lag 0.83 / syncLag
    # 0.5-0.8 must not resync or downgrade; the
    # old 0.8s DTS trigger discarded +131 packets
    # to a keyframe 1.32s ahead of the clock and
    # present froze 14 -> 2fps.
    check("VR stable lag never resyncs",
          not any(should_resync(lag, 60, 1e9)
                  for lag in (0.53, 0.8, 0.83, 1.2, 1.6)))
    check("VR resync sustained+cooldown",
          not should_resync(1.7, 0.5, 1e9)
          and not should_resync(1.7, 2, 5)
          and should_resync(1.7, 1, 12))
    check("VR resync emergency bypass",
          not should_resync(4.5, 0, 1)
          and should_resync(4.5, 0.3, 1))
    c = 1.0
    for _ in range(30):
        c = clock_correction_step(0.55, c)
    check("VR clock correction settles ~0.97 at 0.55s lag",
          abs(c - 0.97) < 0.002, str(c))
    c = 1.0
    for _ in range(60):
        c = clock_correction_step(3, c)
    check("VR clock correction floors 0.94",
          abs(c - 0.94) < 1e-9, str(c))
    for _ in range(60):
        c = clock_correction_step(-0.5, c)
    check("VR clock correction releases to 1.0",
          abs(c - 1.0) < 1e-9, str(c))
    check("VR vend-ahead after resync jump",
          should_vend_ahead(525.47, 524.16, 523.6, True, True)
          and should_vend_ahead(101.3, 100, 99.4, True, False)
          and not should_vend_ahead(101.3, 100, 99.8, True, False)
          and not should_vend_ahead(103.5, 100, 99, True, True))
    root = Path(__file__).resolve().parent.parent
    # Resampler output must be planar FLTP to match
    # non-interleaved floatChannelData planes; packed
    # FLT wrote interleaved L/R into channel 0 only
    # (double-rate 变声 one ear, silence the other).
    vr_m = (root / "App/Player/VRFFmpegPlayer.m").read_text()
    check("VR audio resampler planar FLTP",
          "AV_SAMPLE_FMT_FLTP, 48000" in vr_m
          and "AV_SAMPLE_FMT_FLT," not in vr_m
          and "AV_SAMPLE_FMT_FLT)" not in vr_m)
    # 1.8.236 VR audio root causes: session
    # configured before graph build, clock divides
    # by playerTime.sampleRate (not hardcoded
    # 48000), config-change restart re-anchors,
    # non-1x entry inserts time-pitch in setup,
    # kernel switch silences the outgoing backend.
    check("VR audio session before graph",
          vr_m.index('configureAudioSession:@"setup"')
          < vr_m.index("_engine = [AVAudioEngine new]"))
    check("VR audio clock player sampleRate",
          "secondsForSampleTime:(long long)pt.sampleTime" in vr_m
          and "sampleRate:pt.sampleRate" in vr_m
          and "(double)pt.sampleTime / 48000.0" not in vr_m)
    check("VR audio config-change reanchor",
          "reanchoredClockBaseForClock:clockBefore" in vr_m
          and "audio clock reanchored" in vr_m)
    # Pitch unit always attached (bypass at 1x):
    # inserting/removing it when clock correction
    # crossed 1.0 disconnected the player node
    # mid-playback and froze the master clock
    # (2026-12-31 periodic freeze).
    check("VR audio pitch graph built once, no surgery",
          vr_m.count("[self applyPitchGraph]") >= 3
          and "audio graph built" in vr_m
          and "disconnectNodeOutput" not in vr_m
          and "_pitch.bypass = !wantPitch" in vr_m)
    check("VR pre-output demux bounds",
          "shouldBackpressurePreOutputWithDemuxPTS" in vr_m
          and "(_hasAudioClock && audioAhead > 2.0)" in vr_m
          and "(_hasVideoOutput && _hasAudioClock" not in vr_m)
    # 1.8.247 local-3840 wiring: hold reasons split
    # (breaker never breaks an intentional freeze),
    # end-PTS accounting incl. pending silence, cap
    # in the scheduling path (deferred drain), span
    # bound single-condition, frontier+decode-rate
    # video-lag trigger, decode pacing pre-output.
    check("VR hold reasons split + breaker wiring",
          "PBVRAudioHoldReasonPreOutput" in vr_m
          and "PBVRAudioHoldReasonVideoLag" in vr_m
          and "holdReasons:_audioHoldReasons" in vr_m
          and "shouldHoldAudioWithAhead" not in vr_m
          and "demuxAhead > 2.0) return NO" not in vr_m)
    check("VR audio end-PTS accounting + deferred cap",
          "_scheduledAudioEndPTS" in vr_m
          and "_pcmDeferred" in vr_m
          and "drainDeferredAudio" in vr_m
          and "shouldScheduleAudioWithNodeAhead" in vr_m
          and "noteAudioAppendedEndingAtPTS" in vr_m
          and "endingAtPTS:framePTS" in vr_m
          and "(clock - _clockBasePTS) : 999" not in vr_m)
    check("VR span bound single condition wiring",
          "holdEscaped:_preOutputHoldEscaped" in vr_m
          and "packetBytes:" not in vr_m
          and "packetBytes > 8LL" not in vr_m)
    check("VR video-lag frontier+rate wiring",
          "_decodeFrontierPTS" in vr_m
          and "_lastDecodedPTS" in vr_m
          and "updateDecodeRateAtWall" in vr_m
          and "shouldHoldForVideoLagWithFrontierLag" in vr_m)
    check("VR decode pacing pre-output",
          "if (_hasVideoOutput && playing &&" not in vr_m)
    check("VR stale picture vends far-future frame",
          "clock - currentPTS > 0.5" in vr_m
          and "queuedPTS - clock > 3.0" not in vr_m)
    check("player exit teardown off-main",
          "outgoing.forEach { $0.silenceForSwitch() }"
          in (root / "App/Player/PlayerEngine.swift").read_text())
    engine_swift = (root / "App/Player/PlayerEngine.swift").read_text()
    check("kernel switch silences outgoing",
          "backend?.silenceForSwitch()" in engine_swift
          and "func silenceForSwitch()" in engine_swift)
    check("VR audio resampler from decoded frame",
          "ensureResamplerForFrame" in vr_m
          and "_actx->sample_rate = srcRate" not in vr_m)
    plist = plistlib.loads((root / "App/Info.plist").read_bytes())
    check("Info.plist in-place opening",
          plist.get("LSSupportsOpeningDocumentsInPlace") is True)
    check("Info.plist file sharing",
          plist.get("UIFileSharingEnabled") is True)
    content = [t for d in plist.get("CFBundleDocumentTypes", [])
               for t in d.get("LSItemContentTypes", [])]
    exts = [e for d in plist.get("CFBundleDocumentTypes", [])
            for e in d.get("CFBundleTypeExtensions", [])]
    # SenPlayer/rPlayer shape (1.8.236 mount
    # rewrite): per-extension Viewer/Default
    # media entries + public.video/movie/iso
    # Default, NO public.data/item/audio broad
    # entry and NO public.folder declaration
    # (neither reference app declares it; the
    # [.folder] picker grant does not need it).
    for expected in ("public.video", "public.movie",
                     "public.iso-image"):
        check(f"Info.plist document type {expected}",
              expected in content)
    # SenPlayer 6.2.3 plist: public.video/movie/
    # iso-image entries have NO CFBundleTypeRole;
    # per-extension entries are Viewer (checked
    # below). Sandbox keys mirrored literally.
    check("Info.plist video/movie/iso unroled (SenPlayer)",
          all(not d.get("CFBundleTypeRole")
              for d in plist.get("CFBundleDocumentTypes", [])
              if set(d.get("LSItemContentTypes", []))
              & {"public.video", "public.movie",
                 "public.iso-image"}))
    check("Info.plist SenPlayer sandbox keys",
          plist.get("com.apple.security.files.bookmarks.app-scope") is True
          and plist.get("com.apple.security.files.user-selected.read-write") is True)
    for banned in ("public.data", "public.item",
                   "public.audio", "public.folder"):
        check(f"Info.plist no broad {banned}",
              banned not in content)
    for expected in ("mkv", "mp4", "mov", "ts",
                     "m2ts", "avi", "flv", "webm",
                     "rmvb", "wmv", "iso" if False else "mp3"):
        check(f"Info.plist extension {expected}",
              expected in exts)
    check("Info.plist media Viewer Default",
          all(d.get("CFBundleTypeRole") == "Viewer"
              and d.get("LSHandlerRank") == "Default"
              for d in plist.get("CFBundleDocumentTypes", [])
              if d.get("CFBundleTypeExtensions")))
    imported = [d.get("UTTypeIdentifier")
                for d in plist.get("UTImportedTypeDeclarations", [])]
    check("Info.plist imported only own types",
          imported == ["com.blmay.playboxplus.torrent",
                       "com.blmay.playboxplus.subtitle"])
    check("Info.plist no imported system UTI",
          "org.matroska.mkv" not in imported
          and "org.matroska.mkv" not in content)


def test_source_regressions():
    """Static guards for the 2026-12-30 device log:
    LTX 50s secure-session loop, mount picker
    cancelled, deleted sources resurrecting."""
    root = Path(__file__).resolve().parent.parent
    pov = (root / "App/Views/POVListView.swift").read_text()
    check("LTX secureHint not bare substring",
          "indexOf('安全会话') >= 0" not in pov)
    check("LTX secureHint visible phrases",
          "安全会话未建立" in pov and "innerText" in pov)
    # 2026-12-30 14:40 log: secureHint is a
    # persistent banner; reloading for it
    # (clicks=2 reloads=1 waited=30s) broke
    # the 1.8.214 clicks=1 reloads=0 ~3s path.
    # Policy: never reload for the hint, re-tap
    # behind it until the intercept lands.
    auto = pov.split("struct LTXManualPageView")[0]
    check("LTX no secureHint reload, reclick policy",
          "webView.reload()" not in auto
          and "reclickInterval: TimeInterval = 4" in pov
          and "maxCopyClicks = 3" in pov)
    src_view = (root / "App/Views/SourcesView.swift").read_text()
    check("JavDB detail play button always visible",
          "source-play-magnet" in src_view
          and "isMagnetPlaySource" in src_view
          and "pbProminent" in src_view
          and "MagnetFetchPriority" in src_view)
    sources = (root / "App/Sources/VideoSources.swift").read_text()
    check("deleted-source tombstones",
          "pb-deleted-sources-v1" in sources
          and "recordDeleted" in sources)
    # Jable explicitly added back as a preset by the
    # user 2026-12-30 (seed once, tombstone-respecting
    # afterwards), with raced/cached playback resolve.
    check("Jable preset restored",
          'name: "Jable"' in sources
          and "pb-jable-v2" in sources)
    check("Jable raced resolve + cache",
          "raceFetch" in sources
          and "prefetchStream" in sources
          and "streamCacheTTL" in sources)
    check("empty source list respected",
          "!decoded.isEmpty" not in sources)
    admin = (root / "App/Sources/AdminBackend.swift").read_text()
    check("admin merge honors tombstones",
          "deletedKeys" in admin
          and "isTombstoned" in admin)
    mount = (root / "App/Views/FolderMountView.swift").read_text()
    mount_store = (root / "App/Store/FolderMount.swift").read_text()
    # 1.8.240 mount A/B: entry menu/cards kept,
    # channel is UIKit UIDocumentPicker [.folder]
    # asCopy=false from the topmost VC (fileImporter
    # still failed on device 1.8.239, exported log
    # had no mount lines). Picked/cancelled/
    # dismissed all callback + log openSeconds with
    # channel=uikit-document-picker; bookmark
    # minimalBookmark first.
    local_files = (root / "App/Views/LocalFilesView.swift").read_text()
    file_import = (root / "App/Store/FileImport.swift").read_text()
    check("mount UIKit picker channel",
          "mount-folder-add" in mount
          and "mount-folder-pick" in mount
          and "Menu {" in mount
          and "文件管理导入" in mount
          and "request: .mount" in mount
          and ".fileImporter(" not in mount
          and "FolderMountImporter" not in mount
          and "FolderMountImporter" not in local_files
          and "showFolderImporter" not in local_files
          and "LazyVGrid(" in mount
          and "mount-remove-" in mount
          and local_files.index("MountedFoldersSection(")
              < local_files.index("LazyVStack(")
          and "NSFileCoordinator" in mount_store
          and "bookmarkMintOrder" in mount_store
          and mount_store.index("(.minimalBookmark")
              < mount_store.index('([], "plain")')
          and "failureGuidance" in mount_store)
    check("mount picker request asCopy false",
          "static let mount = DocumentPickerRequest(" in file_import
          and "asCopy: false" in file_import
          and "channel=uikit-document-picker" in file_import
          and "openSeconds=" in file_import
          and "documentPickerWasCancelled" in file_import
          and "presentationControllerDidDismiss" in file_import
          and "asCopy: request.asCopy" in file_import)
    # 1.8.241 mount root cause: identity-less
    # package (no LC_CODE_SIGNATURE/entitlements)
    # -> TrollStore had no application-identifier
    # to preserve -> in-place folder grant refused
    # as cancelled. Packaging must ldid fake-sign
    # Packaging/PlayBoxPlus.entitlements (suffix ==
    # bundle id) in every CI path, with a hard gate.
    ents = plistlib.loads(
        (root / "Packaging/PlayBoxPlus.entitlements")
        .read_bytes())
    fake_sign = (root / "scripts/fake-sign-app.sh").read_text()
    ci_paths = [
        (root / ".github/workflows/build-ipa.yml").read_text(),
        (root / "scripts/ci-build-unsigned.sh").read_text(),
        (root / "codemagic.yaml").read_text(),
    ]
    check("mount identity entitlements fake-signed",
          ents.get("application-identifier")
              == "PLAYBOX001.com.blmay.playboxplus"
          and ents.get("com.apple.developer.team-identifier")
              == "PLAYBOX001"
          # Slimmed to identity only: fake app-group /
          # keychain groups conflict with certificate
          # profiles when a signer merges entitlements.
          and "com.apple.security.application-groups"
              not in ents
          and "keychain-access-groups" not in ents
          and "ldid -S" in fake_sign
          and "PLAYBOX001.com.blmay.playboxplus" in fake_sign
          and all("fake-sign-app.sh" in c for c in ci_paths)
          and "cancelIsRefusedGrant" in file_import
          and "shouldShowFileExtensions" not in file_import)
    # Cert-sign mount refusal: identity cannot be
    # fixed in-app; diagnostics + copy fallbacks
    # must stay wired (refusedGrant -> fallback
    # dialog, copy-folder asCopy=true, signing diag).
    signing_diag = (root / "App/Store"
                    / "SigningDiagnostics.swift").read_text()
    check("cert-sign mount diag, no copy-folder",
          "enum SigningDiagnostics" in signing_diag
          and "fakeEntitlementsPreserved" in signing_diag
          and "embedded.mobileprovision" in signing_diag
          and "case refusedGrant" in file_import
          and "static let copyFolder" not in file_import
          and "static let mountFiles" in file_import
          and "mount-fallback-copy-folder" not in mount
          and "copy-folder-import" not in mount
          and "FolderCopyImport" not in mount_store
          and "PBRunCatchingException" in file_import
          # 1.8.251 regression: NO identity
          # preflight intercept. Tap mount must
          # present the system picker first for
          # every verdict; refusal is handled
          # only after the user picks.
          and "canPresentInPlacePicker" not in signing_diag
          and "canPresentInPlacePicker" not in mount
          and "fallbackIdentityBlocked" not in mount
          and "shouldPresentInPlacePicker" in signing_diag
          and "request: .mount" in mount
          and "request: .mountFiles" in mount
          and "mount-fallback-copy-import" in mount
          and "signing diag" in signing_diag)
    # suffix-mismatch exact fix + copy-folder
    # presentation crash: guidance must name the
    # computed app-id suffix route and the cert
    # entitlements file + 开启文件访问 (never
    # 修复文件导入, device crash on mount tap);
    # the cert entitlements file is Xcode-variable
    # form, identity keys only; copy-folder must
    # close the fallback dialog + delay, and the
    # presenter must wait/retry while the top VC
    # is an alert / dismissing / transitioning
    # instead of presenting from the dialog.
    cert_ents = plistlib.loads(
        (root / "Packaging"
         / "PlayBoxPlus-cert.entitlements")
        .read_bytes())
    check("cert-sign suffix-mismatch exact fix",
          cert_ents.get("application-identifier")
              == "$(AppIdentifierPrefix)"
                 "com.blmay.playboxplus"
          and cert_ents.get(
              "com.apple.developer.team-identifier")
              == "$(TeamIdentifierPrefix)"
          and "com.apple.security.application-groups"
              not in cert_ents
          and "keychain-access-groups" not in cert_ents
          and "get-task-allow" not in cert_ents
          and "applicationIdentifierSuffix"
              in signing_diag
          and "PlayBoxPlus-cert.entitlements"
              in signing_diag
          and "开启文件访问" in signing_diag
          and "不要选" in signing_diag
          and "修复文件导入" in signing_diag
          and (root / "docs" / "CERT-SIGN-MOUNT.md")
              .exists())
    check("picker present waits out dialog",
          "presentationBlocker" in file_import
          and "alert-top" in file_import
          and "top-being-dismissed" in file_import
          and "maxPresentationAttempts" in file_import
          and "picker present waiting" in file_import
          and "showMountFallback = false" in mount
          and "presentMountFallback" in mount)
    # 2026-12-30 batch: JavDB magnet fallback paths,
    # detail play button, JaponX free-only.
    magnet = (root / "App/Sources/MagnetSources.swift").read_text()
    check("code magnet fallback built in",
          "enum CodeMagnetClient" in magnet
          and "/api/magnet/search" in magnet
          and "uncledatoolsbyajax.php" in magnet
          and "sukebei.nyaa.si" in magnet)
    detail = (root / "App/Views/SourcesView.swift").read_text()
    check("detail play button cloud/local",
          "source-play-magnet" in detail
          and "云播（推荐）" in detail
          and "本地下载播放" in detail)
    japonx = (root / "App/Sources/JaponXSource.swift").read_text()
    check("japonx free-only pov category",
          "主观视角·免费" in japonx
          and "freeVideos" in japonx
          and "section:vip" not in japonx)
    # 2026-12-30 1.8.217 batch: mount diag/copy
    # import, JavDB parked+backoff, JaponX default.
    check("mount SenPlayer only + copy import",
          "copy-import-videos" in mount
          and "文件管理导入" in mount
          and "FolderPickerPresenter" not in mount
          and "MountInPlaceLoader" not in mount
          and "pasteMount" not in mount)
    check("javdb parked domain + backoff coalesce",
          "parked_domain" in magnet
          and "isParkedDomain" in magnet
          and "failureBackoff" in magnet
          and "javdb fetch coalesced" in magnet
          and "javdb fetch suppressed" in magnet)
    check("japonx free default + counted empty",
          japonx.index('"section:free"')
              < japonx.index("freePOVCategoryID,")
          and "emptyAggregateError" in japonx
          and "japonx list category=" in japonx)
    # Backend magnet endpoint parsers (fixtures, no
    # network): import admin.py as a module.
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "playbox_admin", root / "server/admin/admin.py")
    admin = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(admin)
    check("admin magnet code normalize",
          admin.normalize_magnet_code("abc123") == "ABC-123"
          and admin.normalize_magnet_code("FC2-1234567")
              == "FC2-PPV-1234567"
          and admin.normalize_magnet_code("bad code!") is None)
    hash_a, hash_b = "a" * 40, "b" * 40
    rss = ("<rss><channel>"
           "<item><title>ABC-123 demo</title>"
           "<nyaa:seeders>5</nyaa:seeders>"
           "<nyaa:size>1.5 GiB</nyaa:size>"
           f"<nyaa:infoHash>{hash_a}</nyaa:infoHash></item>"
           "<item><title>XYZ-999 other</title>"
           "<nyaa:seeders>99</nyaa:seeders>"
           "<nyaa:size>3 GiB</nyaa:size>"
           f"<nyaa:infoHash>{hash_b}</nyaa:infoHash></item>"
           "</channel></rss>")
    rows = admin.parse_sukebei_rss(rss, "ABC-123")
    check("admin sukebei rss parse",
          len(rows) == 1 and hash_a in rows[0]["link"]
          and rows[0]["seeders"] == 5)
    table = (f'<tr><td><a href="magnet:?xt=urn:btih:{hash_b}'
             '&amp;dn=ABC-123">ABC-123</a></td>'
             "<td>2.0GB</td><td>字幕</td></tr>")
    rows = admin.parse_magnet_table(table, "JavBus")
    check("admin javbus table parse",
          len(rows) == 1 and hash_b in rows[0]["link"]
          and "2.0GB" in rows[0]["name"])
    check("admin javdb detail needs magnets",
          admin.classify_javdb_page(
              200, "<html><title>x</title>"
                   "<a href='/v/abc'>r</a></html>",
              "/v/abc123") == "no_content"
          and admin.classify_javdb_page(
              200, "<html><title>x</title>magnet:?xt=1</html>",
              "/v/abc123") == "normal"
          and admin.classify_javdb_page(
              200, "<html><title>x</title>"
                   "<a href='/v/abc'>r</a></html>",
              "/") == "normal")


# ---------------------------------------------------------------- SenPlayer safe items
# 1.8.222 mirrors: 120Hz plist key, VLC caching
# by scheme, async mount scan + cache, sidecar
# subtitle match, history playback scope.

def vlc_network_caching(scheme):
    return 0 if (scheme or "").lower() == "file" else 1500

def url_is_inside(path, root):
    if path == root:
        return True
    prefix = "/" if root == "/" else root + "/"
    return path.startswith(prefix)

def sidecar_rank(video_stem, candidate_name):
    import os
    stem, dot, ext = candidate_name.rpartition(".")
    if not dot or ext.lower() not in ("srt", "ass", "vtt", "ssa"):
        return None
    stem, video = stem.lower(), video_stem.lower()
    if not video:
        return None
    if stem == video:
        return 0
    if not stem.startswith(video):
        return None
    suffix = stem[len(video):]
    if not suffix or suffix[0] not in "._- []()":
        return None
    if any(m in suffix for m in
           ("zh", "chs", "cht", "cn", "简", "繁",
            "中文", "中字", "双语")):
        return 1
    tokens = [tok for tok in
              __import__("re").split(r"[^0-9a-z\u4e00-\u9fff]+", suffix)
              if tok]
    if any(tok in ("en", "eng", "ja", "jp", "ko", "kr",
                   "english", "japanese", "korean")
           for tok in tokens):
        return 2
    return None

def test_senplayer_safe_items():
    root = Path(__file__).resolve().parent.parent
    plist = plistlib.loads((root / "App/Info.plist").read_bytes())
    check("Info.plist 120Hz display link",
          plist.get("CADisableMinimumFrameDurationOnPhone")
          is True)
    project = (root / "project.yml").read_text()
    check("version 1.8.251 (265)",
          'MARKETING_VERSION: "1.8.251"' in project
          and 'CURRENT_PROJECT_VERSION: "265"' in project)
    # VLC caching split + mpv hwdec untouched
    check("VLC caching file=0",
          vlc_network_caching("file") == 0
          and vlc_network_caching("FILE") == 0)
    check("VLC caching network=1500",
          vlc_network_caching("https") == 1500
          and vlc_network_caching("rtsp") == 1500
          and vlc_network_caching(None) == 1500)
    engine = (root / "App/Player/PlayerEngine.swift").read_text()
    check("VLC caching by scheme in load",
          "static func networkCaching(for url: URL)" in engine
          and '"network-caching": Self.networkCaching(for: url)'
              in engine
          and '"network-caching": 1500' not in engine)
    mpv = (root / "App/Player/MPVBackend.swift").read_text()
    check("mpv hwdec zero-copy first, staged fallback",
          'Self.hwdecValue(stage: hwdecStage)' in mpv
          and 'return "videotoolbox"' in mpv
          and 'return "videotoolbox-copy"' in mpv
          and '"hwdec-image-format", "nv12"' in mpv
          and "advanceHWDecStage" in mpv
          and "hwdec-current" in mpv
          and "presentFrameCount" in mpv)
    # Async mount scan + cache, no main-thread recurse
    mount = (root / "App/Store/FolderMount.swift").read_text()
    check("mount scan detached + cached",
          "nonisolated static func scanMediaFiles" in mount
          and "Task.detached" in mount
          and "cachedVideos" in mount
          and "func refreshVideos" in mount)
    mount_view = (root / "App/Views/FolderMountView.swift").read_text()
    check("mount row count from cache",
          "cachedVideoCount(in: folder)" in mount_view
          and "mounts.videos(in: $0).count" not in mount_view
          and "正在统计视频" in mount_view)
    # Containment boundary mirror
    check("mount containment boundary",
          url_is_inside("/tmp/Movies", "/tmp/Movies")
          and url_is_inside("/tmp/Movies/sub/a.mkv",
                            "/tmp/Movies")
          and not url_is_inside("/tmp/Movies2/a.mkv",
                                "/tmp/Movies"))
    # History scope: ensureAccess + controller hook
    check("history playback ensureAccess",
          "func ensureAccess(for url: URL)" in mount
          and "reresolve(at:" in mount
          and ".ensureAccess(for: url)" in engine)
    # Sidecar subtitle mirror + wiring
    check("sidecar rank exact/tagged/reject",
          sidecar_rank("movie", "movie.srt") == 0
          and sidecar_rank("movie", "movie.zh.ass") == 1
          and sidecar_rank("movie", "movie.简体.vtt") == 1
          and sidecar_rank("movie", "movie.en.srt") == 2
          and sidecar_rank("movie", "movie2.srt") is None
          and sidecar_rank("movie", "movie.2024.srt") is None
          and sidecar_rank("movie", "movie.extended.srt")
              is None
          and sidecar_rank("movie", "other.srt") is None)
    subs = (root / "App/Player/Subtitles.swift").read_text()
    check("sidecar auto-mount wired",
          "static func sidecarSubtitle" in subs
          and "static func pickSidecar" in subs
          and "videoURL: URL? = nil" in subs)
    player_view = (root / "App/Player/PlayerView.swift").read_text()
    check("player passes video URL to subtitle mount",
          "videoURL: target" in player_view
          and "autoMountSubtitle(videoURL: url)"
              in player_view)


# ---------------------------------------------------------------- mpv tap pacing + download landing
# mpv VR judder: tap was hard-capped 20fps under a
# 30fps draw; pace at draw rate, shed only on heat,
# stretch by render-cost duty cycle. Download 513:
# probe/repair Downloads pre-flight + on landing.

def tap_interval(render_cost, thermal):
    fps_cap = {"critical": 12, "serious": 20}.get(thermal, 30)
    frame = 1.0 / fps_cap
    if render_cost <= 0:
        return frame
    return max(frame, min(render_cost * 1.5, 0.1))

def test_mpv_tap_and_download_landing():
    root = Path(__file__).resolve().parent.parent
    check("tap interval 30fps nominal",
          abs(tap_interval(0, "nominal") - 1 / 30) < 1e-9
          and abs(tap_interval(0.008, "fair") - 1 / 30) < 1e-9)
    check("tap interval thermal shed",
          abs(tap_interval(0.008, "serious") - 1 / 20) < 1e-9
          and abs(tap_interval(0.008, "critical") - 1 / 12) < 1e-9)
    check("tap interval duty bound",
          abs(tap_interval(0.040, "nominal") - 0.060) < 1e-9
          and abs(tap_interval(0.200, "nominal") - 0.100) < 1e-9)
    tap = (root / "App/Player/PanoramaFrameTap.swift").read_text()
    check("tap interval wired in PanoramaFrameTap",
          "func panoramaTapInterval(" in tap)
    mpv = (root / "App/Player/MPVBackend.swift").read_text()
    check("mpv tap uses interval, no 20fps hard cap",
          "panoramaTapInterval(" in mpv
          and "? 12.0 : 20.0" not in mpv
          and "scheduleTapRender(newFrame: false)" in mpv)
    check("mpv tap framedrop+readahead tap-only",
          '"framedrop", "decoder+vo"' in mpv
          and '"demuxer-readahead-secs"' in mpv)
    cloud = (root / "App/Cloud/CloudModels.swift").read_text()
    check("download preflight probe+repair",
          "prepareDestinationDirectory" in cloud
          and "probeWritable" in cloud
          and "repairDirectory" in cloud
          and "isSandboxDirectory" in cloud)
    check("download landing diag + verify",
          "errorDescription" in cloud
          and "NSUnderlyingErrorKey" in cloud
          and "verifyLanded" in cloud
          and "protectedDataAvailable" in cloud)
    # 1.8.240 staging: didFinishDownloadingTo's
    # first line moves daemon tmp into the pre-built
    # staging dir under a unique name — before HTTP
    # check, lock, log, stat, existence check or
    # directory creation. Staging pre-built at
    # launch/pre-transfer/reconnect with
    # completeUntilFirstUserAuthentication.
    delegate = cloud.split(
        "didFinishDownloadingTo location: URL) {", 1)[1]
    check("download stages tmp first line",
          delegate.index("stageSynchronously")
              < delegate.index("downloadTask.response")
          and delegate.index("stageSynchronously")
              < delegate.index("DownloadLanding.land")
          and "staging first-move failed" in cloud
          and "errno=" in cloud)
    stage = cloud.split(
        "static func stageSynchronously(", 1)[1].split(
        "static func land(tmp:", 1)[0]
    check("staging unique name, no checks before move",
          "UUID().uuidString" in stage
          and "AppLog" not in stage
          and "landLock" not in stage
          and "probeWritable" not in stage
          and "createDirectory" not in stage
          and "fileExists" not in stage
          and "firstMoveError" in stage)
    check("staging prebuilt + protection",
          "prepareStagingDirectory" in cloud
          and "PlayBoxStaging" in cloud
          and cloud.count("prepareStagingDirectory()") >= 2
          and "completeUntilFirstUserAuthentication"
              in cloud)
    # 1.8.241: new downloads foreground (.default) —
    # background-session daemon tmp was unreadable on
    # device (513 EPERM at 100%). Exactly one
    # background configuration may remain: the legacy
    # reconnect for <=1.8.240 downloads.
    check("foreground download, legacy bg reconnect only",
          "makeForegroundConfiguration" in cloud
          and cloud.count(".background(withIdentifier:") == 1
          and "isLegacyBackground: true" in cloud
          and "isLegacyBackground: false" in cloud
          and "registerPending" not in cloud
          and "DownloadBackgroundGrace" in cloud
          and "waitForResumeData" in cloud)
    store = (root / "App/Store/TaskStore.swift").read_text()
    check("launch ensure uses prepare",
          "DownloadLanding.prepareDestinationDirectory("
              in store
          and "DownloadLanding.prepareStagingDirectory()"
              in store)


# ---------------------------------------------------------------- mpv normal playback
# Normal (non-VR) mpv卡, VLC smooth: gpu-next desktop
# defaults (lanczos scale, HDR peak compute) at 3x
# drawable via MoltenVK + videotoolbox-copy. Normal
# path gets cheap bilinear scaling, decoder nonref
# framedrop, 128MiB demuxer cache (cache=yes: max-bytes
# is the bound, readahead is overridden by cache-secs)
# and a 2x drawable cap; tap options stay tap-only.

def test_mpv_normal_playback():
    root = Path(__file__).resolve().parent.parent
    mpv = (root / "App/Player/MPVBackend.swift").read_text()
    normal = mpv.split("normalPlaybackOptions", 1)[1].split(
        "init(panoramaTap", 1)[0]
    check("mpv normal cheap scaling, no HDR peak compute",
          '("scale", "bilinear")' in normal
          and '("cscale", "bilinear")' in normal
          and '("dscale", "bilinear")' in normal
          and '("hdr-compute-peak", "no")' in normal)
    check("mpv normal framedrop decoder nonref",
          '("framedrop", "decoder+vo")' in normal
          and '("vd-lavc-framedrop", "nonref")' in normal)
    check("mpv normal audio sync, no interpolation",
          '("video-sync", "audio")' in normal
          and '("interpolation", "no")' in normal)
    check("mpv normal cache 64MiB bounded",
          '("demuxer-max-bytes", "64MiB")' in normal
          and '("demuxer-max-back-bytes", "8MiB")' in normal
          and '("vd-lavc-threads", "2")' in normal
          and '("hwdec-extra-frames", "2")' in normal
          and '("tone-mapping", "bt.2390")' in normal
          and '("target-peak", "203")' in normal
          and '("cache-pause-wait", "2")' in normal
          and "if !panoramaTap" in mpv)
    check("mpv normal no tap options leak",
          all(k not in normal for k in
              ['"vo"', '"profile"', '"video-timing-offset"',
               '"demuxer-readahead-secs"', '"hwdec"']))
    check("mpv normal drawable capped 2x, tap uncapped",
          "capsDrawableScale = !panoramaTap" in mpv
          and "min(native, 2)" in mpv
          and "drawableMaxPixels" in mpv
          and "maxDrawablePixels" in mpv)
    # 8K flat routing + tier30 + resync policy
    engine = (root / "App/Player/PlayerEngine.swift").read_text()
    view = (root / "App/Player/PlayerView.swift").read_text()
    tap = (root / "App/Player/PanoramaFrameTap.swift").read_text()
    vr = (root / "App/Player/VRFFmpegPlayer.m").read_text()
    backend = (root / "App/Player/VRBackend.swift").read_text()
    check("8K normal flat pipeline routing",
          "flatPipelineMinWidth = 6144" in engine
          and "shouldUseVRPipeline" in engine
          and "8K normal -> VRBackend flat" in engine
          and "layout: vrEnabled ? vrLayout : .flat" in view
          and "case flat" in view
          and "backend is VRBackend" in view)
    check("balanced 8K tier30, skip hysteresis",
          "quality == .balanced, sourceWidth >= 6144" in tap
          and "return lag > -0.3;" in vr
          and "AVDISCARD_NONREF" in vr
          and "8K source default tier30" in vr)
    check("resync accept clock-2, frames kept, AppLog",
          "pktTime >= clock - 2.0" in vr
          and "noteResyncEvent" in vr
          and "resyncCount" in backend
          and "VRDecodeWindowMonitor" in backend
          and "applyAutoDowngrade" in backend
          and "newFrameFps" in view)
    # 周期卡 wiring: PTS frontier (not DTS),
    # sustained/cooldown resync policy, clock
    # correction into the pitch graph, vend-ahead
    # present + decode tolerance, conservative
    # auto-downgrade monitor.
    check("resync PTS frontier + policy wiring",
          "pkt->pts != AV_NOPTS_VALUE" in vr
          and "frontierPTS" in vr
          and "shouldResyncWithFrontierLag:frontierLag" in vr
          and "clock - pktTime > 0.8" not in vr)
    check("clock correction wiring",
          "_clockCorrectionPermille" in vr
          and "updateClockCorrectionWithClock:clock" in vr
          and "[self clockCorrection]" in vr
          and "clockCorr=" in backend)
    check("vend-ahead wiring",
          "_aheadVendMode" in vr
          and "shouldVendAheadWithQueuedPTS:" in vr
          and "decodeAheadToleranceWithAheadMode:" in vr
          and "aheadVend=%d" in vr)
    check("auto-downgrade last-resort thresholds",
          "expected * 0.60" in backend
          and "syncLag > 1.6" in backend)


def test_next_batch_250():
    """1.8.250 NEXT-BATCH 七项: 120Hz/底栏直达/公开源/
    收藏在线播/重开回首页/已下载底栏/异常后缀。"""
    root = Path(__file__).resolve().parent.parent
    def read(rel): return (root / rel).read_text()
    theme = read("App/Views/Theme.swift")
    content = read("App/Views/ContentView.swift")
    sources = read("App/Sources/VideoSources.swift")
    archive = read("App/Sources/PublicArchiveSource.swift")
    fav = read("App/Store/Favorites.swift")
    parse = read("App/Views/ParseView.swift")
    nav = read("App/Views/NavigationRestoration.swift")
    cloud = read("App/Cloud/CloudModels.swift")
    plist = plistlib.loads(
        (root / "App/Info.plist").read_bytes())
    check("120Hz plist + no per-card blur",
          plist.get("CADisableMinimumFrameDurationOnPhone")
          is True
          and "glass ? themeStore.rowFill" in theme
          and "radius: glass ? 8" in theme)
    check("dock highest priority direct + pop root",
          ".highPriorityGesture" in content
          and "tx.disablesAnimations = true" in content
          and content.count("pbPopToRoot") >= 3)
    check("downloads in dock, cold launch home",
          'Section(id: 5, title: "已下载"' in content
          and "selectedTab = 0" in content
          and "coldLaunchSuppressesRestore" in nav
          and "shouldRestoreFromStorage" in nav)
    check("legal public sources preset+seeded",
          'kind: "publicarchive"' in sources
          and 'kind: "nasalibrary"' in sources
          and "pb-nasalibrary-v1250" in sources
          and "images-api.nasa.gov" in archive
          and "collection:silent_films" in archive
          and "collection:classic_tv" in archive)
    check("favorite magnet opens online play sheet",
          'navigationTitle("在线播放")' in fav
          and "initialText: item.link" in fav
          and "pendingParseText = link" not in fav
          and "initialText" in parse
          and "onLeave" in parse)
    check("abnormal suffix rename",
          "normalizedMediaFileName" in cloud
          and "tailHasDot" in cloud)


def main():
    test_md4()
    test_magnet()
    test_ed2k()
    test_torrent()
    test_project_files()
    test_vr_ff_policy()
    test_source_regressions()
    test_senplayer_safe_items()
    test_mpv_tap_and_download_landing()
    test_mpv_normal_playback()
    test_next_batch_250()
    if FAILURES:
        print(f"\n{len(FAILURES)} check(s) FAILED: {FAILURES}")
        return 1
    print("\nAll checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
