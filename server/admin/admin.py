#!/usr/bin/env python3
# PlayBox+ admin: single-file, Python stdlib only.
# Admin UI + public read APIs (sources/announcements) + feedback intake.
import hashlib, hmac, html, ipaddress, json, os, re, secrets, signal, socket
import subprocess, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs, quote

BASE = os.environ.get("PLAYBOX_ADMIN_DIR", "/root/playbox-admin")
PORT = int(os.environ.get("PLAYBOX_ADMIN_PORT", "8080"))
DATA = os.path.join(BASE, "data.json")
UPLOADS = os.path.join(BASE, "uploads")
LOCK = threading.Lock()
SESSIONS = {}  # token -> expiry
RATE = {}      # ip -> [timestamps]

def load():
    try:
        with open(DATA) as f: return json.load(f)
    except Exception:
        return {"password": None, "sources": [], "announcements": [], "feedback": []}

def save(d):
    os.makedirs(BASE, exist_ok=True); os.makedirs(UPLOADS, exist_ok=True)
    tmp = DATA + ".tmp"
    with open(tmp, "w") as f: json.dump(d, f, ensure_ascii=False)
    os.chmod(tmp, 0o600); os.replace(tmp, DATA)

def hash_pw(pw, salt=None):
    salt = salt or secrets.token_hex(16)
    h = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), 200000).hex()
    return {"salt": salt, "hash": h}

def check_pw(pw, rec):
    return rec and hmac.compare_digest(hash_pw(pw, rec["salt"])["hash"], rec["hash"])

def esc(s): return html.escape(str(s or ""), quote=True)

def pov_info():
    # 片单远程更新：数据文件 BASE/pov-index.html，
    # 版本号 = SHA-256 前 16 位，换文件即换版本，
    # 每周更新只需替换该文件（scp 或登录后 POST
    # /api/pov/upload 原始 HTML），不用重编译 IPA。
    fp = os.path.join(BASE, "pov-index.html")
    if not os.path.isfile(fp): return None
    with open(fp, "rb") as f: body = f.read()
    digest = hashlib.sha256(body).hexdigest()
    return {"version": digest[:16], "size": len(body),
            "sha256": digest,
            "updated": int(os.path.getmtime(fp)),
            "url": "/api/pov/index.html"}

PAGE = """<!doctype html><html lang=zh><meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1">
<title>PlayBox+ 后台</title><style>
body{font-family:-apple-system,sans-serif;background:#111;color:#eee;max-width:900px;margin:auto;padding:16px}
a{color:#6cf}input,textarea,select{background:#222;color:#eee;border:1px solid #444;border-radius:8px;padding:8px;width:100%;box-sizing:border-box;margin:4px 0}
button{background:#2a6;color:#fff;border:0;border-radius:8px;padding:8px 16px;margin:4px 2px}
button.del{background:#a33}button.alt{background:#345}.card{background:#1a1a1a;border:1px solid #333;border-radius:12px;padding:12px;margin:12px 0}
.row{display:flex;gap:8px;flex-wrap:wrap}.row>*{flex:1}small{color:#999}img{max-width:100%;border-radius:8px}
</style><h2>PlayBox+ 后台</h2>__BODY__</html>"""

# ---- JavDB backend proxy helpers (v1.8.183) ----
# Same UA as the app (SiteCookieStore.browserUA) so
# upstream sees one consistent browser identity, plus
# an explicit Accept. Responses are classified with
# the app's vocabulary (region_blocked / challenge /
# login_wall / no_content / normal); only normal
# pages are cached or served as 200, bad pages answer
# 502/503 with the category code so the app can tell
# "proxy reached a login wall" from "proxy down".
JAVDB_UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
            "like Mac OS X) AppleWebKit/605.1.15 "
            "(KHTML, like Gecko) Version/16.0 "
            "Mobile/15E148 Safari/604.1")
JAVDB_ACCEPT = ("text/html,application/xhtml+xml,"
                "application/json;q=0.9,*/*;q=0.8")
JAVDB_BUILTIN_HOSTS = ["javdb.com", "javdb36.com",
                       "javdb37.com", "javdb38.com",
                       "javdb39.com", "javdb40.com"]
_HOST_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?"
                      r"(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$")

def normalize_host(raw):
    """'https://javdb36.com/v/x' -> 'javdb36.com' or None."""
    text = str(raw or "").strip().lower()
    if "://" in text: text = text.split("://", 1)[1]
    text = re.split(r"[/?#]", text)[0]
    if "@" in text: text = text.rsplit("@", 1)[1]
    if ":" in text: text = text.split(":", 1)[0]
    text = text.rstrip(".")
    if not _HOST_RE.match(text): return None
    # Bare IP literals are not mirror domains.
    if re.fullmatch(r"\d+\.\d+\.\d+\.\d+", text): return None
    return text

def parse_mirrors(raw):
    """Admin form mirrors field -> validated host list."""
    out = []
    for part in re.split(r"[\s,;]+", str(raw or "")):
        host = normalize_host(part)
        if host and host not in out: out.append(host)
    return out

def javdb_upstream_hosts(d):
    """Rotation order: the javdb source's own url host,
    then its mirrors (existing data structure: mirrors
    list on the source entry, hot-pushed to the app via
    /api/config), then built-in numbered mirrors."""
    hosts = []
    for s in d.get("sources", []):
        if str(s.get("type", "")).lower() != "javdb":
            continue
        for raw in [s.get("url", "")] + list(s.get("mirrors") or []):
            host = normalize_host(raw)
            if host and host not in hosts: hosts.append(host)
    for host in JAVDB_BUILTIN_HOSTS:
        if host not in hosts: hosts.append(host)
    return hosts

def classify_javdb_page(status, body, path=""):
    """Mirror of the app's JavDBClient.classify.
    Detail pages (/v/...) only count as normal when
    the magnet section is actually present: a
    login-walled detail page still links other /v/
    pages, and serving/caching it as normal made the
    app report 取不到磁链 with no fallback trigger."""
    text = body.decode("utf-8", "ignore") \
        if isinstance(body, (bytes, bytearray)) else str(body or "")
    lower = text.lower()
    plain = re.sub(r"<[^>]+>", " ", lower)
    plain = " ".join(plain.replace("&nbsp;", " ").split())
    if ("copyright restrictions" in plain and (
            "prohibited in the country" in plain
            or "prohibited in your country" in plain
            or "not available in your country" in plain
            or "not available in the country" in plain)) \
            or "所在地区禁止" in plain \
            or "所在国家禁止" in plain \
            or "地区禁止访问" in plain \
            or ("版权" in plain
                and ("地区" in plain or "国家" in plain)
                and ("禁止" in plain or "限制访问" in plain
                     or "不提供服务" in plain
                     or "无法访问" in plain)):
        return "region_blocked"
    if status in (403, 429, 503) \
            or "just a moment" in lower or "cf-chl" in lower \
            or "challenges.cloudflare.com/cdn-cgi" in lower \
            or "attention required" in lower:
        return "challenge"
    # JS intermediate: 200, small, no title, no cards,
    # only bounce scripts.
    if status == 200 and len(text) < 8192 \
            and "<title" not in lower and "/v/" not in lower \
            and "<script" in lower \
            and "__ltx_init__" not in lower \
            and ("<script src" in lower
                 or "window.location" in lower
                 or "location.href" in lower
                 or "location.replace" in lower
                 or "document.cookie" in lower
                 or 'http-equiv="refresh"' in lower
                 or "http-equiv='refresh'" in lower):
        return "challenge"
    if status != 200 and status != 401:
        return "upstream"
    # Expected content present beats login markup
    # (hidden login modal on a normal page). Detail
    # pages need actual magnets, not just /v/ links.
    if path.startswith("/v/"):
        if "magnet:" in lower or "ed2k://" in lower:
            return "normal"
    elif "/v/" in lower or "magnet:" in lower:
        return "normal"
    if 'type="password"' in lower or "type='password'" in lower \
            or 'action="/login"' in lower \
            or "action='/login'" in lower \
            or 'action="/users/sign_in"' in lower \
            or "需要登录" in lower or "请先登录" in lower \
            or "请登录后" in lower or "登录后查看" in lower \
            or "you must log in" in lower \
            or "please log in" in lower \
            or "login required" in lower:
        return "login_wall"
    if path.startswith("/v/"):
        return "no_content"
    if "<html" in lower and "<title" in lower:
        return "normal"
    # Explicit search no-result page (app accepts it
    # as a valid empty result, not a wall).
    if "<title" in lower and ("没有找到" in lower
            or "找不到" in lower or "no results" in lower):
        return "normal"
    return "no_content"

# ---- 番号磁链备用取链 (/api/magnet/search) ----
# JavDB detail magnets sit behind a login wall for
# anonymous/region-blocked nodes (backend proxy
# included), so the app falls back by 番号 to public
# indexes: JavBus magnet table (detail-page
# gid/uc/img -> /ajax/uncledatoolsbyajax.php) and
# Sukebei RSS (nyaa:infoHash/seeders/size). Fixed
# hosts only, single-code queries, rate-limited and
# cached; no bulk crawling, no paywall/login bypass.
MAGNET_CODE_RE = re.compile(
    r"^(?:FC2-PPV-\d{5,8}|[A-Z]{2,10}-\d{2,5})$")
MAGNET_CACHE = {}   # code -> (ts, magnets)
MAGNET_CACHE_TTL = 1800
_MAGNET_RE = re.compile(
    r"magnet:\?xt=urn:btih:([0-9a-fA-F]{40})[^\s\"'<>]*")

def normalize_magnet_code(raw):
    text = str(raw or "").strip().upper()
    m = re.fullmatch(r"(FC2)(?:-PPV)?-?(\d{5,8})", text)
    if m: return "FC2-PPV-" + m.group(2)
    m = re.fullmatch(r"([A-Z]{2,10})-?(\d{2,5})", text)
    if m: return m.group(1) + "-" + m.group(2)
    return None

def _magnet_fetch(url, referer=None, timeout=10):
    headers = {"User-Agent": JAVDB_UA,
               "Accept": JAVDB_ACCEPT,
               "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"}
    if referer: headers["Referer"] = referer
    host = urlparse(url).hostname
    if not _public_host(host):
        raise ValueError("unreachable")
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        if r.status != 200:
            raise ValueError("upstream_%d" % r.status)
        return r.read(2 * 1024 * 1024).decode("utf-8", "ignore")

def parse_magnet_table(text, source):
    """Magnet links out of a JavBus ajax table (or
    any HTML), labelled with nearby size/subtitle."""
    out, seen = [], set()
    for m in _MAGNET_RE.finditer(text or ""):
        link = html.unescape(m.group(0))
        key = m.group(1).lower()
        if key in seen: continue
        seen.add(key)
        after = text[m.end():m.end() + 600]
        cut = after.lower().find("magnet:")
        if cut >= 0: after = after[:cut]
        size_m = re.search(
            r"(\d+(?:\.\d+)?\s*(?:GB|MB|GiB|MiB))", after)
        size = size_m.group(1) if size_m else ""
        subtitle = ("字幕" in after or "中字" in after
                    or "subtitle" in after.lower())
        label = " · ".join(x for x in [
            "磁链", size, "字幕" if subtitle else "",
            source] if x)
        out.append({"name": "%d. %s" % (len(out) + 1, label),
                    "link": link, "source": source,
                    "size": size, "seeders": 0})
    return out

def javbus_magnets(code):
    last = "unreachable"
    for host in ("www.javbus.com", "www.javbus.org"):
        try:
            detail = "https://%s/%s" % (host, quote(code))
            page = _magnet_fetch(
                detail, referer="https://%s/" % host)
            gid = re.search(r"var gid\s*=\s*(\d+)", page)
            uc = re.search(r"var uc\s*=\s*(\d+)", page)
            img = re.search(r"var img\s*=\s*'([^']*)'", page)
            if not gid or not uc:
                last = "no_content"; continue
            ajax = ("https://%s/ajax/uncledatoolsbyajax.php"
                    "?gid=%s&lang=zh&img=%s&uc=%s&floor=800"
                    % (host, gid.group(1),
                       quote(img.group(1) if img else "",
                             safe=""),
                       uc.group(1)))
            table = _magnet_fetch(ajax, referer=detail)
            magnets = parse_magnet_table(table, "JavBus")
            if magnets: return magnets
            last = "no_content"
        except Exception as e:
            last = str(e)[:40] or "unreachable"
    raise ValueError(last)

def _rss_field(tag, item):
    m = re.search(r"<%s>(.*?)</%s>" % (re.escape(tag),
                                        re.escape(tag)),
                  item, re.S)
    if not m: return ""
    value = m.group(1).replace("<![CDATA[", "") \
                      .replace("]]>", "")
    return html.unescape(value).strip()

def parse_sukebei_rss(xml, code):
    wanted = re.sub(r"[^A-Z0-9]", "", code.upper())
    rows = []
    for chunk in (xml or "").split("<item>")[1:]:
        item = chunk.split("</item>")[0]
        title = _rss_field("title", item)
        if wanted not in re.sub(
                r"[^A-Z0-9]", "", title.upper()):
            continue
        info_hash = _rss_field("nyaa:infoHash", item).lower()
        if not re.fullmatch(r"[0-9a-f]{40}", info_hash):
            continue
        size = _rss_field("nyaa:size", item)
        try:
            seeders = int(_rss_field("nyaa:seeders", item))
        except Exception:
            seeders = 0
        subtitle = ("字幕" in title or "中字" in title
                    or "-C" in title.upper())
        label = " · ".join(x for x in [
            "磁链", size,
            "做种%d" % seeders if seeders > 0 else "",
            "字幕" if subtitle else "", "Sukebei"] if x)
        link = ("magnet:?xt=urn:btih:%s&dn=%s"
                "&tr=udp%%3A%%2F%%2Ftracker.opentrackr"
                ".org%%3A1337%%2Fannounce"
                "&tr=udp%%3A%%2F%%2Fopen.stealth.si"
                "%%3A80%%2Fannounce"
                % (info_hash, quote(code)))
        rows.append((seeders, {"name": label, "link": link,
                               "source": "Sukebei",
                               "size": size,
                               "seeders": seeders}))
    rows.sort(key=lambda r: -r[0])
    out, seen = [], set()
    for _, row in rows:
        key = row["link"].split("btih:")[1][:40]
        if key in seen: continue
        seen.add(key)
        row = dict(row)
        row["name"] = "%d. %s" % (len(out) + 1, row["name"])
        out.append(row)
    return out

def sukebei_magnets(code):
    url = ("https://sukebei.nyaa.si/?page=rss&q=%s"
           "&s=seeders&o=desc" % quote(code))
    magnets = parse_sukebei_rss(
        _magnet_fetch(url, timeout=12), code)
    if not magnets: raise ValueError("no_content")
    return magnets

def search_code_magnets(code):
    """JavBus + Sukebei in parallel; merge deduped
    by infohash (JavBus first). Returns
    (magnets, errors-dict)."""
    results, errors = {}, {}
    def run(name, fn):
        try: results[name] = fn(code)
        except Exception as e:
            errors[name] = str(e)[:40] or "unreachable"
    threads = [threading.Thread(
                   target=run, args=("javbus", javbus_magnets),
                   daemon=True),
               threading.Thread(
                   target=run, args=("sukebei", sukebei_magnets),
                   daemon=True)]
    for t in threads: t.start()
    for t in threads: t.join(timeout=22)
    magnets, seen = [], set()
    for name in ("javbus", "sukebei"):
        for row in results.get(name, []):
            m = _MAGNET_RE.search(row["link"])
            key = m.group(1).lower() if m else row["link"]
            if key in seen: continue
            seen.add(key)
            magnets.append(row)
    return magnets, errors

# ---- JavDB cover image proxy (/api/javdb/cover) ----
# Device report: JavDB list pages load via the backend
# proxy but covers (c0.jdbstatic.com/covers/...) fail
# direct from the phone — the CDN answers 403 to the
# app's direct requests (hotlink / node dependent).
# The app retries jdbstatic covers through here; the
# server fetches with a rotating JavDB mirror Referer
# (same rotation as /api/javdb/page) and only serves
# bytes that pass an image magic check. Strict
# whitelist: https, *.jdbstatic.com, /covers/ or
# /thumbs/ paths only — this is not a general proxy.
COVER_MAX_BYTES = 5 * 1024 * 1024
COVER_CACHE_TTL = 6 * 3600
COVER_NEG_TTL = 60        # remember failures briefly
COVER_CACHE_MAX = 300     # entries
COVER_CACHE_BYTES = 64 * 1024 * 1024
COVER_CACHE = {}          # url -> (ts, body, ctype)
COVER_NEG = {}            # url -> (ts, category, status)
COVER_LOCK = threading.Lock()
COVER_SEM = threading.BoundedSemaphore(16)
_COVER_HOST_RE = re.compile(r"^(?:[a-z0-9-]+\.)*jdbstatic\.com$")
_COVER_PATH_RE = re.compile(
    r"^/(?:covers|thumbs)/[A-Za-z0-9._~%/-]+$")
_COVER_QUERY_RE = re.compile(r"^[A-Za-z0-9._~%&=+-]{0,200}$")
_COVER_EXTS = (".jpg", ".jpeg", ".png", ".webp",
               ".gif", ".avif")

def validate_cover_url(raw):
    """Normalized cover URL or None if not whitelisted."""
    text = str(raw or "").strip()
    if not text or len(text) > 600: return None
    try:
        u = urlparse(text)
        port = u.port
    except Exception:
        return None
    host = (u.hostname or "").lower()
    if u.scheme != "https" or u.username or u.password:
        return None
    if port not in (None, 443): return None
    if not _COVER_HOST_RE.match(host): return None
    if not _COVER_PATH_RE.match(u.path): return None
    if ".." in u.path.split("/"): return None
    if not u.path.lower().endswith(_COVER_EXTS):
        return None
    if u.query and not _COVER_QUERY_RE.match(u.query):
        return None
    out = "https://" + host + u.path
    if u.query: out += "?" + u.query
    return out

def image_magic_ctype(body):
    """Content-Type from magic bytes, or None."""
    if len(body) < 12: return None
    if body[:3] == b"\xff\xd8\xff": return "image/jpeg"
    if body[:8] == b"\x89PNG\r\n\x1a\n": return "image/png"
    if body[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if body[:4] == b"RIFF" and body[8:12] == b"WEBP":
        return "image/webp"
    if body[4:8] == b"ftyp" and body[8:12] in (
            b"avif", b"avis", b"heic", b"heix",
            b"mif1", b"msf1"):
        return "image/avif"
    return None

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send_body(self, code, body, ctype="text/html; charset=utf-8", extra=None):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(b)
    def json(self, code, obj):
        self.send_body(code, json.dumps(obj, ensure_ascii=False), "application/json; charset=utf-8")
    def redirect(self, to, extra=None):
        self.send_body(303, "", extra={"Location": to, **(extra or {})})
    def read_body(self, limit=9 * 1024 * 1024):
        n = int(self.headers.get("Content-Length") or 0)
        if n > limit: raise ValueError("too large")
        return self.rfile.read(n) if n else b""
    def form(self):
        return {k: v[0] for k, v in parse_qs(self.read_body(1024*1024).decode()).items()}
    def authed(self):
        c = self.headers.get("Cookie") or ""
        for part in c.split(";"):
            if part.strip().startswith("session="):
                t = part.strip()[8:]
                return SESSIONS.get(t, 0) > time.time()
        return False
    def new_session(self):
        t = secrets.token_urlsafe(32); SESSIONS[t] = time.time() + 7 * 86400
        return {"Set-Cookie": f"session={t}; HttpOnly; Path=/; SameSite=Lax; Max-Age=604800"}

    def do_OPTIONS(self):
        self.send_body(204, "", extra={"Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, X-PlayBox-Token"})

    def do_GET(self):
        u = urlparse(self.path); p = u.path; q = parse_qs(u.query)
        d = load()
        if p == "/health": return self.json(200, {"ok": True, "py_spider": True})
        if p == "/api/py-spider/selftest.py":
            return self.send_body(200, PY_SELFTEST, "text/x-python; charset=utf-8")
        if p == "/api/py-spider":
            return self.json(200, {"ok": True, "usage": "POST /api/py-spider",
                "body": {"url": "https://example.com/spider.py",
                         "action": "home|category|detail|search|play",
                         "extend": "optional init() argument",
                         "args": {"tid": "category id", "pg": "1", "filter": False,
                                  "extend": {}, "ids": ["detail id"], "key": "search word",
                                  "quick": False, "flag": "play flag", "id": "play id",
                                  "vipFlags": []},
                         "timeout": "seconds, 5-30, default 20"}})
        if p == "/api/config":
            src = [s for s in sorted(d["sources"], key=lambda x: x.get("sort", 0)) if s.get("enabled")]
            return self.json(200, {"ok": True, "sources": src, "updated": d.get("updated", 0)})
        if p == "/api/javdb/page": return self.javdb_page(q)
        if p == "/api/magnet/search": return self.magnet_search(q)
        if p == "/api/javdb/cover": return self.javdb_cover(q)
        if p == "/api/announcements":
            ann = [a for a in d["announcements"] if a.get("enabled")]
            return self.json(200, {"ok": True, "announcements": ann})
        if p == "/api/pov/version":
            info = pov_info()
            if not info: return self.json(404, {"ok": False, "error": "no pov data"})
            return self.json(200, {"ok": True, **info})
        if p == "/api/pov/index.html":
            fp = os.path.join(BASE, "pov-index.html")
            if not os.path.isfile(fp): return self.json(404, {"ok": False})
            with open(fp, "rb") as f: body = f.read()
            return self.send_body(200, body, "text/html; charset=utf-8",
                extra={"Cache-Control": "no-cache"})
        if p == "/":
            if not d["password"]:
                return self.send_body(200, PAGE.replace("__BODY__","""
                <div class=card><h3>首次设置管理员密码</h3>
                <form method=post action=/setup><input name=code placeholder=设置码（助手给你） required><input type=password name=pw placeholder=设置密码 required>
                <input type=password name=pw2 placeholder=再输一次 required><button>设置并登录</button></form></div>"""))
            if not self.authed():
                return self.send_body(200, PAGE.replace("__BODY__","""
                <div class=card><h3>登录</h3><form method=post action=/login>
                <input type=password name=pw placeholder=管理员密码 required><button>登录</button></form></div>"""))
            return self.send_body(200, PAGE.replace("__BODY__",self.admin_html(d)))
        if p.startswith("/file/"):
            if not self.authed(): return self.json(401, {"ok": False})
            name = os.path.basename(p[6:])
            fp = os.path.join(UPLOADS, name)
            if not os.path.isfile(fp): return self.json(404, {"ok": False})
            ctype = "image/jpeg" if name.endswith((".jpg", ".jpeg")) else \
                    "image/png" if name.endswith(".png") else "text/plain; charset=utf-8"
            with open(fp, "rb") as f: return self.send_body(200, f.read(), ctype)
        return self.json(404, {"ok": False, "error": "not found"})


    # JavDB backend proxy: server fetches JavDB
    # (user proxies are region-blocked; server is not).
    # Anonymous only, whitelisted paths, rate-limited.
    # No captcha bypass, no stored login cookie.
    # v1.8.183: upstream rotates the javdb source's
    # mirrors + built-ins; every response is
    # classified and only normal pages are cached /
    # served 200 — bad pages answer 502/503 with the
    # category code instead of being cached as if
    # they were content (the old code cached region /
    # challenge / login pages for 10 minutes).
    JAVDB_CACHE = {}
    def javdb_page(self, q):
        path = (q.get("path") or [""])[0]
        if not re.fullmatch(r"/(search\?q=[^&]{1,80}&f=all|v/[A-Za-z0-9_-]{1,32}|censored(\?page=\d{1,3})?|uncensored(\?page=\d{1,3})?|western(\?page=\d{1,3})?|rankings/movies(\?page=\d{1,3})?|\?page=\d{1,3})?", path):
            return self.json(400, {"ok": False, "error": "bad path"})
        ip = self.headers.get("CF-Connecting-IP") or self.client_address[0]
        now = time.time()
        RATE.setdefault("javdb:"+ip, [])
        RATE["javdb:"+ip] = [t for t in RATE["javdb:"+ip] if now-t < 60]
        if len(RATE["javdb:"+ip]) >= 30:
            return self.json(429, {"ok": False, "error": "too many"})
        RATE["javdb:"+ip].append(now)
        hit = self.JAVDB_CACHE.get(path)
        if hit and now-hit[0] < 600:
            if classify_javdb_page(200, hit[1], path) == "normal":
                return self.send_body(200, hit[1], "text/html; charset=utf-8",
                    extra={"X-PlayBox-JavDB-Category": "normal"})
            del self.JAVDB_CACHE[path]  # never serve a bad page from cache
        hosts = javdb_upstream_hosts(load())
        deadline = now + 20  # app waits 25s; rotation must fit
        tried, worst = [], None  # worst = (priority, category, status)
        priority = {"region_blocked": 5, "login_wall": 4,
                    "challenge": 3, "no_content": 2,
                    "upstream": 1, "unreachable": 0}
        for host in hosts:
            remaining = deadline - time.time()
            if remaining <= 1: break
            if not _public_host(host):
                continue  # mirrors are admin-set; still no SSRF to private hosts
            tried.append(host)
            req = urllib.request.Request("https://"+host+path, headers={
                "User-Agent": JAVDB_UA,
                "Accept": JAVDB_ACCEPT,
                "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
                "Cookie": "over18=1"})
            try:
                with urllib.request.urlopen(req, timeout=min(8, remaining)) as r:
                    status, body = r.status, r.read(2*1024*1024)
            except urllib.error.HTTPError as e:
                status = e.code
                try: body = e.read(512*1024)
                except Exception: body = b""
            except Exception:
                category, status = "unreachable", 0
                cand = (priority[category], category, status)
                if worst is None or cand[0] > worst[0]: worst = cand
                continue
            category = classify_javdb_page(status, body, path)
            if category == "normal" and status == 200:
                self.JAVDB_CACHE[path] = (time.time(), body)
                if len(self.JAVDB_CACHE) > 200: self.JAVDB_CACHE.clear()
                return self.send_body(200, body, "text/html; charset=utf-8",
                    extra={"X-PlayBox-JavDB-Category": "normal",
                           "X-PlayBox-JavDB-Host": host})
            cand = (priority.get(category, 1), category, status)
            if worst is None or cand[0] > worst[0]: worst = cand
        category = worst[1] if worst else "unreachable"
        code = 503 if category in ("region_blocked", "challenge",
                                   "login_wall") else 502
        return self.json(code, {"ok": False, "error": category,
                                "category": category,
                                "upstream_status": worst[2] if worst else 0,
                                "tried": tried})

    # 番号磁链备用取链: JavBus + Sukebei parallel
    # (see search_code_magnets). Single code only,
    # rate-limited, success cached 30 min.
    def magnet_search(self, q):
        code = normalize_magnet_code((q.get("code") or [""])[0])
        if not code or not MAGNET_CODE_RE.match(code):
            return self.json(400, {"ok": False,
                                   "error": "bad code"})
        ip = self.headers.get("CF-Connecting-IP") \
            or self.client_address[0]
        now = time.time()
        RATE.setdefault("magnet:" + ip, [])
        RATE["magnet:" + ip] = [
            t for t in RATE["magnet:" + ip] if now - t < 60]
        if len(RATE["magnet:" + ip]) >= 30:
            return self.json(429, {"ok": False,
                                   "error": "too many"})
        RATE["magnet:" + ip].append(now)
        hit = MAGNET_CACHE.get(code)
        if hit and now - hit[0] < MAGNET_CACHE_TTL:
            return self.json(200, {"ok": True, "code": code,
                                   "magnets": hit[1],
                                   "cached": True})
        magnets, errors = search_code_magnets(code)
        if magnets:
            MAGNET_CACHE[code] = (time.time(), magnets)
            if len(MAGNET_CACHE) > 500: MAGNET_CACHE.clear()
            return self.json(200, {"ok": True, "code": code,
                                   "magnets": magnets,
                                   "errors": errors})
        return self.json(502, {"ok": False, "code": code,
                               "magnets": [],
                               "error": "no_content",
                               "errors": errors})

    # JavDB cover proxy: fetch a whitelisted jdbstatic
    # cover/thumbnail with rotating mirror Referers.
    # Only magic-verified image bytes are cached/served;
    # failures answer 502 with the category (e.g.
    # upstream_403 when the CDN blocks this server too)
    # so the app log shows the real reason.
    def javdb_cover(self, q):
        url = validate_cover_url((q.get("url") or [""])[0])
        if not url:
            return self.json(400, {"ok": False,
                                   "error": "bad cover url"})
        ip = self.headers.get("CF-Connecting-IP") \
            or self.client_address[0]
        now = time.time()
        # A poster grid bursts dozens of covers at once;
        # the cap is abuse protection, not pacing.
        RATE.setdefault("javdbcover:"+ip, [])
        RATE["javdbcover:"+ip] = [
            t for t in RATE["javdbcover:"+ip]
            if now-t < 60]
        if len(RATE["javdbcover:"+ip]) >= 300:
            return self.json(429, {"ok": False,
                                   "error": "too many"})
        RATE["javdbcover:"+ip].append(now)
        with COVER_LOCK:
            hit = COVER_CACHE.get(url)
            neg = COVER_NEG.get(url)
        if hit and now-hit[0] < COVER_CACHE_TTL:
            return self.send_body(
                200, hit[1], hit[2], extra={
                    "Cache-Control":
                        "public, max-age=86400",
                    "X-PlayBox-Cover-Cache": "hit"})
        if neg and now-neg[0] < COVER_NEG_TTL:
            return self.json(502, {
                "ok": False, "error": neg[1],
                "category": neg[1],
                "upstream_status": neg[2],
                "cached_failure": True})
        if not _public_host(urlparse(url).hostname):
            return self.json(502, {
                "ok": False, "error": "unreachable",
                "category": "unreachable",
                "upstream_status": 0})
        if not COVER_SEM.acquire(timeout=5):
            return self.json(503, {"ok": False,
                                   "error": "busy",
                                   "category": "busy"})
        try:
            return self._javdb_cover_fetch(url)
        finally:
            COVER_SEM.release()

    def _javdb_cover_fetch(self, url):
        deadline = time.time() + 18  # app waits 25s
        referers = ["https://"+h+"/" for h in
                    javdb_upstream_hosts(load())]
        tried, category, status = [], "unreachable", 0
        opener = urllib.request.build_opener(_NoRedirect)
        for referer in referers:
            if deadline - time.time() <= 1: break
            tried.append(urlparse(referer).hostname)
            cur = url
            for _hop in range(4):  # redirects stay whitelisted
                remaining = deadline - time.time()
                if remaining <= 1: break
                req = urllib.request.Request(cur, headers={
                    "User-Agent": JAVDB_UA,
                    "Accept": "image/avif,image/webp,"
                              "image/*,*/*;q=0.8",
                    "Accept-Language":
                        "zh-CN,zh;q=0.9,en;q=0.8",
                    "Referer": referer,
                    "Sec-Fetch-Dest": "image",
                    "Sec-Fetch-Mode": "no-cors",
                    "Sec-Fetch-Site": "cross-site"})
                try:
                    with opener.open(
                            req,
                            timeout=min(6, remaining)) as r:
                        status = r.status
                        body = r.read(COVER_MAX_BYTES + 1)
                except urllib.error.HTTPError as e:
                    status = e.code
                    loc = e.headers.get("Location") \
                        if e.headers else None
                    if status in (301, 302, 303, 307, 308) \
                            and loc:
                        nxt = validate_cover_url(
                            urllib.request.urljoin(cur, loc))
                        if nxt and _public_host(
                                urlparse(nxt).hostname):
                            cur = nxt
                            continue
                        category = "bad_redirect"
                    else:
                        category = f"upstream_{status}"
                    break
                except Exception:
                    category, status = "unreachable", 0
                    break
                if status != 200:
                    category = f"upstream_{status}"
                    break
                if len(body) > COVER_MAX_BYTES:
                    category = "too_large"
                    break
                ctype = image_magic_ctype(body)
                if not ctype:
                    # Challenge/placeholder page with a
                    # 200: try the next Referer, never
                    # cache or serve it as a cover.
                    category = "not_image"
                    break
                with COVER_LOCK:
                    COVER_CACHE[url] = (time.time(),
                                        body, ctype)
                    COVER_NEG.pop(url, None)
                    total = sum(len(v[1]) for v in
                                COVER_CACHE.values())
                    while COVER_CACHE and (
                            len(COVER_CACHE)
                            > COVER_CACHE_MAX
                            or total > COVER_CACHE_BYTES):
                        old = min(
                            COVER_CACHE,
                            key=lambda k:
                                COVER_CACHE[k][0])
                        total -= len(COVER_CACHE[old][1])
                        del COVER_CACHE[old]
                return self.send_body(
                    200, body, ctype, extra={
                        "Cache-Control":
                            "public, max-age=86400",
                        "X-PlayBox-Cover-Cache": "miss",
                        "X-PlayBox-Cover-Referer":
                            urlparse(referer).hostname})
        with COVER_LOCK:
            COVER_NEG[url] = (time.time(), category, status)
            if len(COVER_NEG) > 500: COVER_NEG.clear()
        return self.json(502, {
            "ok": False, "error": category,
            "category": category,
            "upstream_status": status,
            "tried_referers": tried})

    def admin_html(self, d):
        src = ""
        for s in sorted(d["sources"], key=lambda x: x.get("sort", 0)):
            src += f"""<div class=card><form method=post action=/source/save>
            <input type=hidden name=id value="{s['id']}">
            <div class=row><input name=name value="{esc(s.get('name'))}" placeholder=名称>
            <input name=type value="{esc(s.get('type'))}" placeholder="类型(maccms/html/...)">
            <input name=sort type=number value="{s.get('sort',0)}" placeholder=排序></div>
            <input name=url value="{esc(s.get('url'))}" placeholder=接口地址>
            <input name=mirrors value="{esc(' '.join(s.get('mirrors') or []))}" placeholder="备用域名 mirrors（空格分隔，javdb 轮换/热推用）">
            <input name=note value="{esc(s.get('note'))}" placeholder=备注>
            <label><input type=checkbox name=enabled style="width:auto" {'checked' if s.get('enabled') else ''}> 启用</label>
            <button>保存</button></form>
            <form method=post action=/source/delete><input type=hidden name=id value="{s['id']}">
            <button class=del>删除</button></form></div>"""
        ann = ""
        for a in d["announcements"]:
            ann += f"""<div class=card><form method=post action=/ann/save>
            <input type=hidden name=id value="{a['id']}">
            <input name=title value="{esc(a.get('title'))}" placeholder=标题>
            <textarea name=content placeholder=内容>{esc(a.get('content'))}</textarea>
            <label><input type=checkbox name=enabled style="width:auto" {'checked' if a.get('enabled') else ''}> 启用</label>
            <button>保存</button></form>
            <form method=post action=/ann/delete><input type=hidden name=id value="{a['id']}">
            <button class=del>删除</button></form></div>"""
        fb = ""
        for f in reversed(d["feedback"]):
            img = f'<img src="/file/{f["photo"]}">' if f.get("photo") else ""
            log = f'<p><a href="/file/{f["log"]}">查看日志</a></p>' if f.get("log") else ""
            fb += f"""<div class=card><b>【{esc(f.get('category'))}】</b>
            <small>{time.strftime('%Y-%m-%d %H:%M', time.localtime(f.get('time',0)))}</small>
            <p>{esc(f.get('text'))}</p>{img}{log}
            <form method=post action=/feedback/delete><input type=hidden name=id value="{f['id']}">
            <button class=del>删除</button></form></div>"""
        return f"""
        <p><a href=/api/config>源配置接口</a> · <a href=/api/announcements>公告接口</a></p>
        <form method=post action=/logout><button class=alt>退出登录</button></form>
        <h3>视频源</h3>{src}
        <div class=card><h4>新增源</h4><form method=post action=/source/save>
        <div class=row><input name=name placeholder=名称 required><input name=type placeholder=类型>
        <input name=sort type=number value=0></div>
        <input name=url placeholder=接口地址>
        <input name=mirrors placeholder="备用域名 mirrors（空格分隔，javdb 轮换/热推用）">
        <input name=note placeholder=备注>
        <label><input type=checkbox name=enabled style="width:auto" checked> 启用</label>
        <button>添加</button></form></div>
        <h3>公告</h3>{ann}
        <div class=card><h4>新增公告</h4><form method=post action=/ann/save>
        <input name=title placeholder=标题><textarea name=content placeholder=内容></textarea>
        <label><input type=checkbox name=enabled style="width:auto" checked> 启用</label>
        <button>添加</button></form></div>
        <h3>反馈（{len(d['feedback'])}）</h3>{fb or '<p><small>暂无</small></p>'}"""

    def do_POST(self):
        p = urlparse(self.path).path
        try:
            if p == "/api/feedback": return self.feedback_in()
            if p == "/api/py-spider": return self.py_spider_in()
            if p == "/api/pov/upload":
                if not self.authed():
                    return self.json(401, {"ok": False})
                body = self.read_body(20 * 1024 * 1024)
                if len(body) < 100_000 or \
                        "主观视角片单".encode() not in body[:8192]:
                    return self.json(400, {"ok": False,
                        "error": "not a pov page"})
                os.makedirs(BASE, exist_ok=True)
                tmp = os.path.join(BASE, "pov-index.html.tmp")
                with open(tmp, "wb") as fh: fh.write(body)
                os.replace(tmp, os.path.join(BASE, "pov-index.html"))
                return self.json(200, {"ok": True, **pov_info()})
            f = self.form()
            with LOCK:
                d = load()
                if p == "/setup":
                    if d["password"]: return self.json(403, {"ok": False})
                    try: code = open(os.path.join(BASE, "setup-code.txt")).read().strip()
                    except Exception: code = ""
                    if not code or not hmac.compare_digest(f.get("code",""), code):
                        return self.send_body(403, PAGE.replace("__BODY__","<p>设置码不对 <a href=/>返回</a></p>"))
                    if not f.get("pw") or f["pw"] != f.get("pw2"):
                        return self.send_body(400, PAGE.replace("__BODY__","<p>两次密码不一致 <a href=/>返回</a></p>"))
                    d["password"] = hash_pw(f["pw"]); save(d)
                    return self.redirect("/", self.new_session())
                if p == "/login":
                    if check_pw(f.get("pw", ""), d["password"]):
                        return self.redirect("/", self.new_session())
                    return self.send_body(401, PAGE.replace("__BODY__","<p>密码不对 <a href=/>返回</a></p>"))
                if not self.authed(): return self.redirect("/")
                if p == "/logout":
                    return self.redirect("/", {"Set-Cookie": "session=; Path=/; Max-Age=0"})
                if p == "/source/save":
                    sid = f.get("id") or uuid.uuid4().hex[:12]
                    old = next((x for x in d["sources"]
                                if x["id"] == sid), {})
                    # mirrors must survive a save: the old
                    # form rebuilt the item without it, so
                    # editing any field silently wiped the
                    # JavDB mirror list (app hot-push and
                    # backend rotation both read it).
                    mirrors = parse_mirrors(f["mirrors"]) \
                        if "mirrors" in f \
                        else list(old.get("mirrors") or [])
                    item = {"id": sid,
                            "name": f.get("name", ""), "type": f.get("type", ""),
                            "url": f.get("url", ""), "note": f.get("note", ""),
                            "mirrors": mirrors,
                            "sort": int(f.get("sort") or 0), "enabled": f.get("enabled") == "on"}
                    d["sources"] = [s for s in d["sources"] if s["id"] != item["id"]] + [item]
                elif p == "/source/delete":
                    d["sources"] = [s for s in d["sources"] if s["id"] != f.get("id")]
                elif p == "/ann/save":
                    item = {"id": f.get("id") or uuid.uuid4().hex[:12],
                            "title": f.get("title", ""), "content": f.get("content", ""),
                            "enabled": f.get("enabled") == "on"}
                    d["announcements"] = [a for a in d["announcements"] if a["id"] != item["id"]] + [item]
                elif p == "/ann/delete":
                    d["announcements"] = [a for a in d["announcements"] if a["id"] != f.get("id")]
                elif p == "/feedback/delete":
                    for x in d["feedback"]:
                        if x["id"] == f.get("id"):
                            for k in ("photo", "log"):
                                if x.get(k):
                                    try: os.remove(os.path.join(UPLOADS, x[k]))
                                    except OSError: pass
                    d["feedback"] = [x for x in d["feedback"] if x["id"] != f.get("id")]
                else:
                    return self.json(404, {"ok": False})
                d["updated"] = int(time.time()); save(d)
            return self.redirect("/")
        except ValueError:
            return self.json(413, {"ok": False, "error": "too large"})
        except Exception as e:
            return self.json(500, {"ok": False, "error": str(e)[:100]})

    def feedback_in(self):
        ip = self.headers.get("X-Forwarded-For", self.client_address[0]).split(",")[0].strip()
        now = time.time()
        RATE[ip] = [t for t in RATE.get(ip, []) if now - t < 60]
        if len(RATE[ip]) >= 5: return self.json(429, {"ok": False, "error": "too many"})
        RATE[ip].append(now)
        ctype = self.headers.get("Content-Type") or ""
        body = self.read_body()
        fields, files = {}, {}
        if "multipart/form-data" in ctype:
            boundary = ctype.split("boundary=")[-1].strip().encode()
            for part in body.split(b"--" + boundary):
                if b"\r\n\r\n" not in part: continue
                head, data = part.split(b"\r\n\r\n", 1)
                data = data.rstrip(b"\r\n-")
                name = ""
                for seg in head.decode(errors="ignore").split(";"):
                    seg = seg.strip()
                    if seg.startswith('name="'): name = seg[6:-1]
                if not name: continue
                if b"filename=" in head and data: files[name] = data
                else: fields[name] = data.decode(errors="ignore")
        else:
            fields = {k: v[0] for k, v in parse_qs(body.decode(errors="ignore")).items()}
        if fields.get("website"): return self.json(400, {"ok": False})
        cat = {"bug": "Bug", "feature": "功能建议"}.get(fields.get("category", ""), "Bug")
        text = fields.get("text", "").strip()[:8000]
        if not text and not files: return self.json(400, {"ok": False, "error": "empty"})
        fid = uuid.uuid4().hex[:12]; entry = {"id": fid, "category": cat, "text": text, "time": int(now)}
        os.makedirs(UPLOADS, exist_ok=True)
        photo = files.get("photo")
        if photo:
            if len(photo) > 5 * 1024 * 1024: return self.json(413, {"ok": False})
            ext = ".jpg" if photo[:3] == b"\xff\xd8\xff" else ".png" if photo[:4] == b"\x89PNG" else None
            if not ext: return self.json(400, {"ok": False, "error": "photo type"})
            entry["photo"] = fid + ext
            with open(os.path.join(UPLOADS, entry["photo"]), "wb") as fh: fh.write(photo)
        log = files.get("log")
        if log:
            if len(log) > 1024 * 1024: return self.json(413, {"ok": False})
            entry["log"] = fid + ".txt"
            with open(os.path.join(UPLOADS, entry["log"]), "wb") as fh: fh.write(log)
        with LOCK:
            d = load(); d["feedback"].append(entry); save(d)
        return self.json(200, {"ok": True})

# ---- .py spider execution (POST /api/py-spider) ----
# Downloads a TVBox-style python spider (class Spider) and runs one action in
# a sandboxed subprocess: import allowlist + audit hook (no file write, no
# process, public http/https only on ports 80/443), rlimits, hard timeout.
# Optional gate: set PLAYBOX_PY_SPIDER_TOKEN and send X-PlayBox-Token.

PY_SPIDER_TOKEN = os.environ.get("PLAYBOX_PY_SPIDER_TOKEN", "")
PY_MAX_CODE = 1024 * 1024          # spider .py size cap
PY_CACHE_TTL = 600                 # seconds
PY_CACHE = {}                      # url -> (fetched_at, code)
PY_CACHE_LOCK = threading.Lock()
PY_SEM = threading.BoundedSemaphore(4)   # concurrent spider runs
PY_RATE = {}                       # ip -> [timestamps], 60/min

def _public_host(host):
    """True only if host resolves exclusively to public IPs (SSRF guard)."""
    if not host or host.lower() in ("localhost",):
        return False
    try:
        infos = socket.getaddrinfo(host, None, proto=socket.IPPROTO_TCP)
    except Exception:
        return False
    if not infos:
        return False
    for info in infos:
        try:
            ip = ipaddress.ip_address(info[4][0])
        except Exception:
            return False
        if (ip.is_private or ip.is_loopback or ip.is_link_local or
                ip.is_multicast or ip.is_reserved or ip.is_unspecified):
            return False
    return True

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None

def download_spider(url):
    """Fetch spider code with size cap + in-memory cache. Returns (code, cached)."""
    now = time.time()
    with PY_CACHE_LOCK:
        hit = PY_CACHE.get(url)
        if hit and now - hit[0] < PY_CACHE_TTL:
            return hit[1], True
    opener = urllib.request.build_opener(_NoRedirect)
    cur = url
    for _ in range(6):
        u = urlparse(cur)
        if u.scheme not in ("http", "https") or not _public_host(u.hostname):
            raise ValueError("url host not allowed")
        req = urllib.request.Request(cur, headers={
            "User-Agent": "Mozilla/5.0 (PlayBox+ py-spider)",
            "Accept": "text/plain, text/x-python, */*"})
        try:
            resp = opener.open(req, timeout=10)
        except urllib.error.HTTPError as e:
            if e.code in (301, 302, 303, 307, 308) and e.headers.get("Location"):
                cur = urllib.request.urljoin(cur, e.headers["Location"])
                continue
            raise ValueError(f"download http {e.code}")
        with resp:
            raw = resp.read(PY_MAX_CODE + 1)
        break
    else:
        raise ValueError("too many redirects")
    if len(raw) > PY_MAX_CODE:
        raise ValueError("spider file too large (>1MB)")
    try:
        code = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        code = raw.decode("gb18030", errors="replace")
    if not re.search(r"(?m)^\s*class\s+Spider\b", code):
        raise ValueError("no class Spider in file")
    with PY_CACHE_LOCK:
        if len(PY_CACHE) >= 32:
            PY_CACHE.pop(min(PY_CACHE, key=lambda k: PY_CACHE[k][0]), None)
        PY_CACHE[url] = (now, code)
    return code, False

def run_spider(code, action, args, extend, timeout):
    payload = json.dumps({"code": code, "action": action, "args": args,
                          "extend": extend, "timeout": timeout}).encode()
    env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "LANG": "C.UTF-8",
           "PYTHONIOENCODING": "utf-8", "HOME": "/tmp"}
    workdir = tempfile.mkdtemp(prefix="py-spider-")
    try:
        proc = subprocess.Popen(
            [sys.executable, "-I", "-c", PY_RUNNER],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, cwd=workdir, env=env,
            start_new_session=True)
        try:
            out, err = proc.communicate(payload, timeout=timeout + 5)
        except subprocess.TimeoutExpired:
            try: os.killpg(proc.pid, signal.SIGKILL)
            except Exception: proc.kill()
            proc.wait()
            raise TimeoutError(f"spider timeout after {timeout}s")
    finally:
        try: os.rmdir(workdir)
        except OSError: pass
    line = out.decode("utf-8", "replace").strip().splitlines()
    if not line:
        tail = err.decode("utf-8", "replace").strip()[-300:]
        raise RuntimeError(f"spider runner died rc={proc.returncode} {tail}")
    try:
        return json.loads(line[-1])
    except Exception:
        raise RuntimeError("spider runner bad output")

def _py_spider_in(self):
    ip = self.headers.get("X-Forwarded-For", self.client_address[0]).split(",")[0].strip()
    now = time.time()
    PY_RATE[ip] = [t for t in PY_RATE.get(ip, []) if now - t < 60]
    if len(PY_RATE[ip]) >= 60:
        return self.json(429, {"ok": False, "error": "too many requests (60/min)"})
    PY_RATE[ip].append(now)
    if PY_SPIDER_TOKEN and not hmac.compare_digest(
            self.headers.get("X-PlayBox-Token", ""), PY_SPIDER_TOKEN):
        return self.json(401, {"ok": False, "error": "bad token"})
    try:
        body = json.loads(self.read_body(256 * 1024) or b"{}")
    except Exception:
        return self.json(400, {"ok": False, "error": "body must be JSON"})
    if not isinstance(body, dict):
        return self.json(400, {"ok": False, "error": "body must be a JSON object"})
    url = str(body.get("url") or "").strip()
    action = str(body.get("action") or "").strip().lower()
    if action not in ("home", "category", "detail", "search", "play"):
        return self.json(400, {"ok": False,
            "error": "action must be home|category|detail|search|play"})
    if urlparse(url).scheme not in ("http", "https"):
        return self.json(400, {"ok": False, "error": "url must be http(s)"})
    args = body.get("args") if isinstance(body.get("args"), dict) else {}
    for k in ("tid", "pg", "page", "filter", "ids", "id", "key", "wd",
              "quick", "flag", "vipFlags", "vip_flags", "withVideo"):
        if k in body and k not in args:
            args[k] = body[k]
    extend = body.get("extend", "")
    try:
        timeout = max(5, min(30, int(body.get("timeout") or 20)))
    except Exception:
        timeout = 20
    if not PY_SEM.acquire(timeout=3):
        return self.json(429, {"ok": False, "error": "spider busy, retry"})
    started = time.time()
    try:
        code, cached = download_spider(url)
        result = run_spider(code, action, args, extend, timeout)
    except TimeoutError as e:
        return self.json(504, {"ok": False, "error": str(e)})
    except ValueError as e:
        return self.json(502, {"ok": False, "error": str(e)[:200]})
    except Exception as e:
        return self.json(502, {"ok": False, "error": str(e)[:300]})
    finally:
        PY_SEM.release()
    elapsed = int((time.time() - started) * 1000)
    if not result.get("ok"):
        return self.json(502, {"ok": False, "action": action,
                               "error": str(result.get("error"))[:500],
                               "cached": cached, "elapsed_ms": elapsed})
    return self.json(200, {"ok": True, "action": action, "data": result.get("data"),
                           "cached": cached, "elapsed_ms": elapsed})

H.py_spider_in = _py_spider_in

PY_RUNNER = r'''
import sys, os, io, re, json, time, ssl, types, signal, inspect, resource
import traceback, ipaddress, urllib.parse, urllib.request, urllib.error
import http.cookiejar, gzip as _gzip, html.parser, xml.etree.ElementTree
import collections, itertools, functools, datetime, base64, hashlib, hmac
import math, random, string, html, unicodedata, zlib, copy, uuid, decimal
import fractions, statistics, textwrap, difflib, heapq, bisect, array
import struct, binascii, codecs, enum, dataclasses, abc, contextlib
import warnings, typing, threading, queue, calendar, operator, http.cookies

_PAYLOAD = json.loads(sys.stdin.buffer.read().decode("utf-8"))
_TIMEOUT = max(3, min(30, int(_PAYLOAD.get("timeout") or 20)))
_REAL_OUT = sys.stdout
_PRINTED = [0]
def _capped_print(*a, **k):
    _PRINTED[0] += sum(len(str(x)) for x in a)
    if _PRINTED[0] < 65536:
        print(*a, file=sys.stderr, **{kk: vv for kk, vv in k.items()
                                      if kk in ("sep", "end")})

# ---- http client (the only network path spiders get) ----
_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
       "(KHTML, like Gecko) Chrome/124.0 Safari/537.36")
class _Resp:
    def __init__(self, status, headers, content, url):
        self.status_code = status; self.headers = headers
        self.content = content; self.url = url; self.encoding = None
        self.cookies = {}
        ct = headers.get("Content-Type", "") if hasattr(headers, "get") else ""
        m = re.search(r"charset=([\w-]+)", ct or "")
        if m: self.encoding = m.group(1)
    @property
    def apparent_encoding(self):
        try: self.content.decode("utf-8"); return "utf-8"
        except Exception: return "gb18030"
    @property
    def text(self):
        enc = self.encoding or self.apparent_encoding
        try: return self.content.decode(enc, errors="replace")
        except Exception: return self.content.decode("utf-8", errors="replace")
    def json(self, **k): return json.loads(self.text)
    def raise_for_status(self):
        if self.status_code >= 400: raise Exception("http %s" % self.status_code)
    def iter_content(self, chunk_size=8192):
        for i in range(0, len(self.content), chunk_size):
            yield self.content[i:i + chunk_size]
    @property
    def ok(self): return self.status_code < 400

def _http(method, url, headers=None, data=None, params=None, json_data=None,
          cookies=None, timeout=None, verify=True, jar=None, **kw):
    if params:
        url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params, doseq=True)
    if urllib.parse.urlparse(url).scheme not in ("http", "https"):
        raise ValueError("only http/https allowed")
    body = None
    hdrs = {"User-Agent": _UA, "Accept-Encoding": "gzip"}
    if headers: hdrs.update({str(k): str(v) for k, v in dict(headers).items()})
    if json_data is not None:
        body = json.dumps(json_data).encode()
        hdrs.setdefault("Content-Type", "application/json")
    elif data is not None:
        if isinstance(data, dict):
            body = urllib.parse.urlencode(data, doseq=True).encode()
            hdrs.setdefault("Content-Type", "application/x-www-form-urlencoded")
        elif isinstance(data, str): body = data.encode()
        else: body = bytes(data)
    if cookies:
        if isinstance(cookies, dict):
            hdrs["Cookie"] = "; ".join("%s=%s" % kv for kv in cookies.items())
        else: hdrs["Cookie"] = str(cookies)
    handlers = []
    if jar is not None:
        handlers.append(urllib.request.HTTPCookieProcessor(jar))
    if verify is False:
        handlers.append(urllib.request.HTTPSHandler(
            context=ssl._create_unverified_context()))
    opener = urllib.request.build_opener(*handlers)
    req = urllib.request.Request(url, data=body, headers=hdrs,
                                 method=method.upper())
    t = timeout[1] if isinstance(timeout, (tuple, list)) else timeout
    t = max(1, min(15, float(t or 10)))
    try:
        resp = opener.open(req, timeout=t)
        status, rheaders, final = resp.status, resp.headers, resp.geturl()
        raw = resp.read(8 * 1024 * 1024 + 1)
    except urllib.error.HTTPError as e:
        status, rheaders, final = e.code, e.headers, e.geturl()
        raw = e.read(8 * 1024 * 1024 + 1)
    if len(raw) > 8 * 1024 * 1024: raise ValueError("response too large (>8MB)")
    if (rheaders.get("Content-Encoding") or "").lower() == "gzip":
        try: raw = _gzip.decompress(raw)
        except Exception: pass
    return _Resp(status, rheaders, raw, final)

class _Session:
    def __init__(self):
        self.headers = {"User-Agent": _UA}; self.cookies = {}
        self._jar = http.cookiejar.CookieJar()
    def request(self, method, url, **kw):
        hdrs = dict(self.headers); hdrs.update(kw.pop("headers", None) or {})
        kw.setdefault("jar", self._jar)
        return _http(method, url, headers=hdrs, **kw)
    def get(self, url, **kw): return self.request("GET", url, **kw)
    def post(self, url, **kw): return self.request("POST", url, **kw)
    def head(self, url, **kw): return self.request("HEAD", url, **kw)
    def put(self, url, **kw): return self.request("PUT", url, **kw)
    def delete(self, url, **kw): return self.request("DELETE", url, **kw)
    def close(self): pass

def _mk_requests():
    m = types.ModuleType("requests")
    m.get = lambda url, **kw: _http("GET", url, **kw)
    m.post = lambda url, **kw: _http("POST", url, **kw)
    m.head = lambda url, **kw: _http("HEAD", url, **kw)
    m.put = lambda url, **kw: _http("PUT", url, **kw)
    m.delete = lambda url, **kw: _http("DELETE", url, **kw)
    m.request = lambda method, url, **kw: _http(method, url, **kw)
    m.Session = _Session; m.Response = _Resp
    exc = types.ModuleType("requests.exceptions")
    for n in ("RequestException", "ConnectionError", "Timeout", "HTTPError",
              "TooManyRedirects", "InvalidURL", "ChunkedEncodingError"):
        setattr(exc, n, type(n, (Exception,), {}))
    m.exceptions = exc
    utils = types.ModuleType("requests.utils")
    utils.quote = urllib.parse.quote; utils.unquote = urllib.parse.unquote
    m.utils = utils
    return m
_REQUESTS = _mk_requests()

# ---- TVBox base.spider stand-in ----
class _BaseSpider:
    def __init__(self, *a, **k):
        self.extend = ""; self.headers = {"User-Agent": _UA}
    def getName(self): return type(self).__name__
    def init(self, extend=""): self.extend = extend
    def homeContent(self, filter=False): return {}
    def homeVideoContent(self): return {"list": []}
    def categoryContent(self, tid, pg, filter, extend): return {"list": []}
    def detailContent(self, ids): return {"list": []}
    def searchContent(self, key, quick, pg="1"): return {"list": []}
    def playerContent(self, flag, id, vipFlags): return {}
    def fetch(self, url, headers=None, cookies=None, **kw):
        return _http("GET", url, headers=headers or self.headers,
                     cookies=cookies, **kw)
    def post(self, url, data=None, headers=None, cookies=None, **kw):
        return _http("POST", url, headers=headers or self.headers,
                     data=data, cookies=cookies, **kw)
    def regStr(self, reg, src, group=1):
        m = re.search(reg, src or "", re.S)
        return m.group(group) if m else ""
    def cleanText(self, src):
        return re.sub(r"<[^>]+>", "", src or "").strip()

def _mk_module(_name, **attrs):
    m = types.ModuleType(_name)
    for k, v in attrs.items(): setattr(m, k, v)
    return m

_base_pkg = _mk_module("base")
_base_spider = _mk_module("base.spider", Spider=_BaseSpider)
_base_pkg.spider = _base_spider

import posixpath as _pp
_fake_os = _mk_module("os", path=_pp, sep="/", name="posix", environ={},
    getcwd=lambda: "/tmp", urandom=os.urandom, linesep="\n",
    cpu_count=lambda: 1, getenv=lambda k, d=None: d)
_fake_sys = _mk_module("sys", path=[], argv=[], platform="linux",
    version=sys.version, version_info=sys.version_info, maxsize=sys.maxsize,
    byteorder=sys.byteorder, modules={}, stdout=sys.stderr, stderr=sys.stderr,
    setrecursionlimit=lambda n: None, getrecursionlimit=lambda: 1000,
    exit=lambda c=0: (_ for _ in ()).throw(SystemExit(c)))
class _Logger:
    def __getattr__(self, n): return lambda *a, **k: None
_fake_logging = _mk_module("logging", getLogger=lambda n=None: _Logger(),
    basicConfig=lambda **k: None, DEBUG=10, INFO=20, WARNING=30, ERROR=40)
_fake_tb = _mk_module("traceback", format_exc=lambda *a, **k: "",
    print_exc=lambda *a, **k: None, format_exception=lambda *a, **k: [])

# ---- mini bs4 (find/find_all/select/text/get subset) ----
class _Tag:
    def __init__(self, name, attrs=None, parent=None):
        self.name = name; self.attrs = dict(attrs or {})
        self.parent = parent; self.contents = []
    @property
    def children(self): return iter(self.contents)
    @property
    def descendants(self):
        for c in self.contents:
            yield c
            if isinstance(c, _Tag):
                yield from c.descendants
    @property
    def text(self):
        out = []
        for c in self.contents:
            out.append(c.text if isinstance(c, _Tag) else str(c))
        return "".join(out)
    def get_text(self, separator="", strip=False):
        parts = [c.get_text(separator, strip) if isinstance(c, _Tag) else str(c)
                 for c in self.contents]
        s = separator.join(p for p in parts if p)
        return s.strip() if strip else s
    @property
    def string(self):
        return self.contents[0] if len(self.contents) == 1 and \
            isinstance(self.contents[0], str) else None
    @property
    def strings(self):
        for c in self.descendants:
            if isinstance(c, str): yield c
    def get(self, key, default=None):
        v = self.attrs.get(key, default)
        return v
    def __getitem__(self, key): return self.attrs[key]
    def has_attr(self, key): return key in self.attrs
    def _match(self, name, attrs):
        if name and self.name != name: return False
        for k, v in (attrs or {}).items():
            if k == "class_": k = "class"
            cur = self.attrs.get(k)
            if v is True:
                if cur is None: return False
            elif k == "class":
                if v not in (cur or "").split(): return False
            elif cur != v: return False
        return True
    def find_all(self, name=None, attrs=None, recursive=True, limit=None, **kw):
        if isinstance(name, (list, tuple)):
            out = []
            for n in name: out += self.find_all(n, attrs, recursive, None, **kw)
            return out[:limit] if limit else out
        if kw:
            attrs = dict(attrs or {}); attrs.update(kw)
        pool = self.descendants if recursive else iter(self.contents)
        out = [c for c in pool if isinstance(c, _Tag) and c._match(name, attrs)]
        return out[:limit] if limit else out
    def find(self, name=None, attrs=None, recursive=True, **kw):
        r = self.find_all(name, attrs, recursive, 1, **kw)
        return r[0] if r else None
    def find_parent(self, name=None, attrs=None, **kw):
        p = self.parent
        while p is not None:
            if isinstance(p, _Tag) and p._match(name, attrs): return p
            p = p.parent
        return None
    @property
    def next_sibling(self):
        if not self.parent: return None
        sib = self.parent.contents; i = sib.index(self)
        return sib[i + 1] if i + 1 < len(sib) else None
    @property
    def previous_sibling(self):
        if not self.parent: return None
        sib = self.parent.contents; i = sib.index(self)
        return sib[i - 1] if i > 0 else None
    def select(self, selector):
        out = []
        for group in selector.split(","):
            steps = re.findall(r">|[^\s>]+", group.strip())
            cur = [self]; child_only = False
            for step in steps:
                if step == ">": child_only = True; continue
                nxt = []
                for base in cur:
                    pool = base.contents if child_only else base.descendants
                    for c in pool:
                        if isinstance(c, _Tag) and _css_match(c, step):
                            nxt.append(c)
                cur, child_only = nxt, False
            for c in cur:
                if c not in out: out.append(c)
        return out
    def select_one(self, selector):
        r = self.select(selector)
        return r[0] if r else None
    def decompose(self): pass
    def extract(self): return self
    def prettify(self): return self.text
    def __repr__(self): return "<%s %r>" % (self.name, self.attrs)
    __str__ = lambda self: self.text

def _css_match(tag, step):
    m = re.match(r"^([a-zA-Z][\w-]*)?", step)
    name = m.group(1) if m else None
    if name and tag.name != name.lower(): return False
    for cls in re.findall(r"\.([\w-]+)", step):
        if cls not in (tag.attrs.get("class") or "").split(): return False
    for idv in re.findall(r"#([\w-]+)", step):
        if tag.attrs.get("id") != idv: return False
    for attr, val in re.findall(r"\[([\w-]+)(?:[*^$]?=([^\]]+))?\]", step):
        cur = tag.attrs.get(attr)
        if cur is None: return False
        if val and val.strip("\"'") not in cur: return False
    return True

class _SoupParser(html.parser.HTMLParser):
    VOID = {"br", "img", "hr", "input", "meta", "link", "source", "area",
            "base", "col", "embed", "track", "wbr"}
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.root = _Tag("[document]"); self.stack = [self.root]
    def handle_starttag(self, tag, attrs):
        t = _Tag(tag, {k: (v or "") for k, v in attrs}, self.stack[-1])
        self.stack[-1].contents.append(t)
        if tag not in self.VOID: self.stack.append(t)
    def handle_startendtag(self, tag, attrs):
        self.stack[-1].contents.append(
            _Tag(tag, {k: (v or "") for k, v in attrs}, self.stack[-1]))
    def handle_endtag(self, tag):
        for i in range(len(self.stack) - 1, 0, -1):
            if self.stack[i].name == tag:
                del self.stack[i:]; break
    def handle_data(self, data):
        if data: self.stack[-1].contents.append(data)

def _beautiful_soup(markup, features=None, **kw):
    if isinstance(markup, bytes):
        markup = markup.decode("utf-8", errors="replace")
    p = _SoupParser(); p.feed(str(markup or ""))
    return p.root
_bs4 = _mk_module("bs4", BeautifulSoup=_beautiful_soup, Tag=_Tag,
                  SoupStrainer=lambda *a, **k: None)

# ---- mini Crypto.Cipher.AES (pure python, ECB/CBC/CFB/OFB/CTR) ----
def _gf_mul(a, b):
    p = 0
    for _ in range(8):
        if b & 1: p ^= a
        a = ((a << 1) ^ 0x11b) & 0xff if a & 0x80 else a << 1
        b >>= 1
    return p
def _gf_inv(a):
    if a == 0: return 0
    for i in range(1, 256):
        if _gf_mul(a, i) == 1: return i
_SBOX = []
for _i in range(256):
    _x = _gf_inv(_i); _s = _x
    for _r in (1, 2, 3, 4):
        _s ^= ((_x << _r) | (_x >> (8 - _r))) & 0xff
    _SBOX.append((_s ^ 0x63) & 0xff)
_INV_SBOX = [0] * 256
for _i, _v in enumerate(_SBOX): _INV_SBOX[_v] = _i
_RCON = [1]
for _i in range(14): _RCON.append(_gf_mul(_RCON[-1], 2))

class _AES:
    block_size = 16; key_size = (16, 24, 32)
    MODE_ECB, MODE_CBC, MODE_CFB, MODE_OFB, MODE_CTR = 1, 2, 3, 5, 6
    def __init__(self, key, mode, iv=None, nonce=None, segment_size=8,
                 initial_value=0, counter=None, **kw):
        if len(key) not in (16, 24, 32): raise ValueError("bad AES key size")
        self.mode = mode; self.iv = bytes(iv or nonce or b"\0" * 16)
        self.segment_size = segment_size; self.initial_value = initial_value
        self.nonce = bytes(nonce or b""); self.counter = counter
        nk = len(key) // 4; self.nr = nk + 6
        w = [list(key[i:i + 4]) for i in range(0, len(key), 4)]
        for i in range(nk, 4 * (self.nr + 1)):
            t = list(w[i - 1])
            if i % nk == 0:
                t = [_SBOX[t[1]] ^ _RCON[i // nk - 1], _SBOX[t[2]],
                     _SBOX[t[3]], _SBOX[t[0]]]
            elif nk > 6 and i % nk == 4:
                t = [_SBOX[x] for x in t]
            w.append([w[i - nk][j] ^ t[j] for j in range(4)])
        self._rk = w
    def _add_rk(self, s, rnd):
        for c in range(4):
            for r in range(4): s[r + 4 * c] ^= self._rk[rnd * 4 + c][r]
    def _enc_block(self, blk):
        s = list(blk); self._add_rk(s, 0)
        for rnd in range(1, self.nr + 1):
            s = [_SBOX[x] for x in s]
            s = [s[r + 4 * ((c + r) % 4)] for c in range(4) for r in range(4)]
            # reorder back to column-major index r+4c
            s = [s[c * 4 + r] for c in range(4) for r in range(4)] \
                if False else s
            if rnd < self.nr:
                for c in range(4):
                    a = s[4 * c:4 * c + 4]
                    s[4 * c + 0] = _gf_mul(a[0], 2) ^ _gf_mul(a[1], 3) ^ a[2] ^ a[3]
                    s[4 * c + 1] = a[0] ^ _gf_mul(a[1], 2) ^ _gf_mul(a[2], 3) ^ a[3]
                    s[4 * c + 2] = a[0] ^ a[1] ^ _gf_mul(a[2], 2) ^ _gf_mul(a[3], 3)
                    s[4 * c + 3] = _gf_mul(a[0], 3) ^ a[1] ^ a[2] ^ _gf_mul(a[3], 2)
            self._add_rk(s, rnd)
        return bytes(s)
    def _dec_block(self, blk):
        s = list(blk); self._add_rk(s, self.nr)
        for rnd in range(self.nr - 1, -1, -1):
            s = [s[r + 4 * ((c - r) % 4)] for c in range(4) for r in range(4)]
            s = [_INV_SBOX[x] for x in s]
            self._add_rk(s, rnd)
            if rnd > 0:
                for c in range(4):
                    a = s[4 * c:4 * c + 4]
                    s[4 * c + 0] = _gf_mul(a[0], 14) ^ _gf_mul(a[1], 11) ^ _gf_mul(a[2], 13) ^ _gf_mul(a[3], 9)
                    s[4 * c + 1] = _gf_mul(a[0], 9) ^ _gf_mul(a[1], 14) ^ _gf_mul(a[2], 11) ^ _gf_mul(a[3], 13)
                    s[4 * c + 2] = _gf_mul(a[0], 13) ^ _gf_mul(a[1], 9) ^ _gf_mul(a[2], 14) ^ _gf_mul(a[3], 11)
                    s[4 * c + 3] = _gf_mul(a[0], 11) ^ _gf_mul(a[1], 13) ^ _gf_mul(a[2], 9) ^ _gf_mul(a[3], 14)
        return bytes(s)
    def _ctr_block(self, i):
        if self.counter is not None:
            v = self.counter()
            return v if isinstance(v, bytes) else bytes(v)
        n = len(self.nonce)
        ctr = (self.initial_value + i).to_bytes(16 - n, "big")
        return self.nonce + ctr
    def encrypt(self, data): return self._crypt(bytes(data), True)
    def decrypt(self, data): return self._crypt(bytes(data), False)
    def _crypt(self, data, enc):
        mode, out, prev = self.mode, bytearray(), self.iv[:16].ljust(16, b"\0")
        if mode == self.MODE_CTR or mode == self.MODE_OFB:
            for i in range(0, len(data), 16):
                if mode == self.MODE_CTR:
                    ks = self._enc_block(self._ctr_block(i // 16))
                else:
                    prev = self._enc_block(prev); ks = prev
                out += bytes(x ^ y for x, y in zip(data[i:i + 16], ks))
            return bytes(out)
        if mode == self.MODE_CFB and self.segment_size == 8:
            reg = prev
            for b in data:
                k = self._enc_block(reg)[0]; c = b ^ k
                out.append(c); reg = reg[1:] + bytes([c if enc else b])
            return bytes(out)
        if len(data) % 16: raise ValueError("data not multiple of block size")
        for i in range(0, len(data), 16):
            blk = data[i:i + 16]
            if mode == self.MODE_ECB:
                out += self._enc_block(blk) if enc else self._dec_block(blk)
            elif mode == self.MODE_CBC:
                if enc:
                    prev = self._enc_block(bytes(x ^ y for x, y in zip(blk, prev)))
                    out += prev
                else:
                    out += bytes(x ^ y for x, y in
                                 zip(self._dec_block(blk), prev)); prev = blk
            elif mode == self.MODE_CFB:
                ks = self._enc_block(prev)
                res = bytes(x ^ y for x, y in zip(blk, ks)); out += res
                prev = res if enc else blk
            else: raise ValueError("unsupported AES mode")
        return bytes(out)
    @staticmethod
    def new(key, mode, **kw): return _AES(key, mode, **kw)

def _pad(data, bs, style="pkcs7"):
    n = bs - len(data) % bs
    return bytes(data) + bytes([n]) * n
def _unpad(data, bs, style="pkcs7"):
    if not data or data[-1] > bs or data[-1] == 0: raise ValueError("bad pad")
    return bytes(data[:-data[-1]])
def _hash_mod(name):
    class H:
        def __init__(self, data=b""): self._h = hashlib.new(name, data)
        def update(self, data): self._h.update(data)
        def digest(self): return self._h.digest()
        def hexdigest(self): return self._h.hexdigest()
    return _mk_module("Crypto.Hash." + name.upper(), new=lambda data=b"": H(data))
_crypto = _mk_module("Crypto")
_cipher_pkg = _mk_module("Crypto.Cipher", AES=_AES)
_util_pkg = _mk_module("Crypto.Util")
_padding = _mk_module("Crypto.Util.Padding", pad=_pad, unpad=_unpad)
_hash_pkg = _mk_module("Crypto.Hash")
_crypto.Cipher = _cipher_pkg; _crypto.Util = _util_pkg; _crypto.Hash = _hash_pkg
_util_pkg.Padding = _padding
for _hn in ("md5", "sha1", "sha256", "sha512"):
    setattr(_hash_pkg, _hn.upper(), _hash_mod(_hn))

# ---- import gate ----
_real_import = __builtins__["__import__"] if isinstance(__builtins__, dict) \
    else __builtins__.__import__
_urllib_pkg = _mk_module("urllib", parse=urllib.parse)
_urllib_req = _mk_module("urllib.request", urlopen=lambda url, *a, **k:
    _UrlResp(_http("GET", url.full_url if hasattr(url, "full_url") else str(url),
                   headers=dict(getattr(url, "headers", {}) or {}),
                   data=getattr(url, "data", None),
                   timeout=k.get("timeout"))),
    Request=urllib.request.Request, quote=urllib.parse.quote,
    unquote=urllib.parse.unquote, urljoin=urllib.parse.urljoin,
    urlencode=urllib.parse.urlencode, build_opener=lambda *a, **k:
    (_ for _ in ()).throw(ImportError("urllib opener not supported, use requests")))
class _UrlResp:
    def __init__(self, r): self._r = r; self.status = r.status_code
        # headers/status for urllib-style callers
    def read(self, n=-1):
        return self._r.content if n is None or n < 0 else self._r.content[:n]
    def __enter__(self): return self
    def __exit__(self, *a): pass
    @property
    def headers(self): return self._r.headers
    def geturl(self): return self._r.url
_urllib_err = _mk_module("urllib.error", URLError=urllib.error.URLError,
                         HTTPError=urllib.error.HTTPError)
_urllib_pkg.request = _urllib_req; _urllib_pkg.error = _urllib_err
_http_pkg = _mk_module("http", cookies=http.cookies)
_httpx = _mk_module("httpx", get=lambda url, **kw: _http("GET", url, **kw),
    post=lambda url, **kw: _http("POST", url, **kw),
    Client=lambda **kw: _Session(), AsyncClient=None)
_curl = _mk_module("curl_cffi"); _curl.requests = _REQUESTS
_SHIMS = {"requests": _REQUESTS, "base": _base_pkg, "base.spider": _base_spider,
          "os": _fake_os, "sys": _fake_sys, "logging": _fake_logging,
          "traceback": _fake_tb, "bs4": _bs4, "Crypto": _crypto,
          "Crypto.Cipher": _cipher_pkg, "Crypto.Util": _util_pkg,
          "Crypto.Util.Padding": _padding, "Crypto.Hash": _hash_pkg,
          "urllib": _urllib_pkg, "urllib.parse": urllib.parse,
          "urllib.request": _urllib_req, "urllib.error": _urllib_err,
          "http": _http_pkg, "http.cookies": http.cookies,
          "httpx": _httpx, "curl_cffi": _curl,
          "curl_cffi.requests": _REQUESTS}
for _hn in ("MD5", "SHA1", "SHA256", "SHA512"):
    _SHIMS["Crypto.Hash." + _hn] = getattr(_hash_pkg, _hn)
_ALLOWED = {"re", "json", "time", "datetime", "calendar", "math", "random",
    "string", "base64", "hashlib", "hmac", "html", "collections", "itertools",
    "functools", "operator", "unicodedata", "gzip", "zlib", "io", "copy",
    "uuid", "xml", "decimal", "fractions", "statistics", "textwrap",
    "difflib", "heapq", "bisect", "array", "struct", "binascii", "codecs",
    "enum", "dataclasses", "abc", "contextlib", "warnings", "typing",
    "threading", "queue", "email"}
_UNSUPPORTED = {"lxml", "parsel", "pyquery", "aiohttp", "websocket", "selenium",
                "Crypto.PublicKey", "cryptography", "nacl", "execjs", "quickjs"}

def _safe_import(name, globals=None, locals=None, fromlist=(), level=0):
    if level: raise ImportError("relative import not supported")
    top = name.split(".")[0]
    if name in _UNSUPPORTED or top in _UNSUPPORTED:
        raise ImportError("module %s not supported in py-spider sandbox" % name)
    if name in _SHIMS:
        return _SHIMS[name] if fromlist else _SHIMS[top]
    if top in _SHIMS and name.startswith(top + "."):
        # e.g. from requests.exceptions import X
        mod = _SHIMS.get(name)
        if mod is not None: return mod if fromlist else _SHIMS[top]
        raise ImportError("module %s not supported in py-spider sandbox" % name)
    if top not in _ALLOWED:
        raise ImportError("module %s not allowed in py-spider sandbox" % name)
    mod = _real_import(name, globals, locals, fromlist, level)
    return mod if fromlist else sys.modules[top]

# ---- sandbox: rlimits, drop uid, audit hook ----
def _sandbox():
    try: resource.setrlimit(resource.RLIMIT_CPU, (_TIMEOUT + 2, _TIMEOUT + 5))
    except Exception: pass
    for res, val in ((resource.RLIMIT_AS, 512 * 1024 * 1024),
                     (resource.RLIMIT_FSIZE, 0),
                     (resource.RLIMIT_NOFILE, 128),
                     (resource.RLIMIT_CORE, 0)):
        try: resource.setrlimit(res, (val, val))
        except Exception: pass
    try:
        os.setgroups([]); os.setgid(65534); os.setuid(65534)
    except Exception: pass
    os.umask(0o777)
    stdlib = os.path.dirname(os.__file__)
    ok_prefix = (stdlib, sys.base_prefix, "/etc/ssl", "/etc/ca-certificates",
                 "/usr/lib/ssl", "/dev/null", "/dev/urandom")
    banned_top = {"os", "sys", "subprocess", "socket", "shutil", "pathlib",
                  "importlib", "ctypes", "multiprocessing", "pty", "commands"}
    def hook(event, args):
        if event == "open":
            path, mode, flags = (list(args) + [None, 0])[:3]
            if isinstance(path, int): return
            p = os.path.abspath(str(path))
            write = (flags or 0) & (os.O_WRONLY | os.O_RDWR | os.O_CREAT |
                                    os.O_TRUNC | os.O_APPEND)
            if write or not p.startswith(ok_prefix):
                raise PermissionError("file access blocked: %s" % p[:120])
        elif event == "import":
            mod = str(args[0]).split(".")[0]
            if mod in banned_top and mod not in ("os", "sys"):
                raise ImportError("module %s blocked" % mod)
            if mod in ("subprocess", "ctypes", "multiprocessing", "shutil"):
                raise ImportError("module %s blocked" % mod)
        elif event in ("compile", "exec"):
            fn = ""
            if event == "compile" and len(args) > 1: fn = str(args[1])
            if event == "exec" and args:
                fn = getattr(args[0], "co_filename", "")
            if fn in ("<string>", "<input>", "<stdin>"):
                raise PermissionError("dynamic code blocked")
        elif event == "socket.connect":
            addr = args[1] if len(args) > 1 else None
            if isinstance(addr, tuple) and len(addr) >= 2:
                ip, port = addr[0], addr[1]
                if port not in (80, 443):
                    raise PermissionError("only ports 80/443 allowed")
                try:
                    ipa = ipaddress.ip_address(ip)
                except Exception:
                    raise PermissionError("bad connect address")
                if (ipa.is_private or ipa.is_loopback or ipa.is_link_local or
                        ipa.is_multicast or ipa.is_reserved or
                        ipa.is_unspecified):
                    raise PermissionError("private address blocked")
        elif event.startswith(("os.", "subprocess.", "ctypes.", "shutil.",
                               "socket.bind", "socket.listen",
                               "socket.sendto", "socket.sendmsg",
                               "sys.addaudithook", "sys.settrace",
                               "sys.setprofile", "pty.", "urllib.Request")):
            if event == "urllib.Request":
                url = str(args[0]) if args else ""
                if urllib.parse.urlparse(url).scheme not in ("http", "https"):
                    raise PermissionError("only http/https allowed")
                return
            raise PermissionError("blocked: %s" % event)
    sys.addaudithook(hook)
    def _alarm(sig, frm): raise TimeoutError("spider timeout")
    signal.signal(signal.SIGALRM, _alarm)
    signal.setitimer(signal.ITIMER_REAL, _TIMEOUT)

# ---- dispatch ----
def _call(fn, *candidates):
    try:
        params = [p for p in inspect.signature(fn).parameters.values()
                  if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD)]
        var = any(p.kind == p.VAR_POSITIONAL
                  for p in inspect.signature(fn).parameters.values())
        n = len(candidates) if var else min(len(params), len(candidates))
    except (TypeError, ValueError):
        n = len(candidates)
    return fn(*candidates[:n])

def _normalize(data):
    if isinstance(data, (bytes, bytearray)):
        data = data.decode("utf-8", "replace")
    if isinstance(data, str):
        s = data.strip()
        if s[:1] in "{[":
            try: data = json.loads(s)
            except Exception: pass
    text = json.dumps(data, ensure_ascii=False,
                      default=lambda o: str(o)[:500])
    if len(text) > 2 * 1024 * 1024:
        raise ValueError("spider result too large (>2MB)")
    return json.loads(text)

def _main():
    code = _PAYLOAD.get("code") or ""
    action = _PAYLOAD.get("action") or "home"
    args = _PAYLOAD.get("args") or {}
    extend = _PAYLOAD.get("extend", "")
    compiled = compile(code, "<spider>", "exec")
    _sandbox()
    import builtins as _b
    safe_builtins = {k: getattr(_b, k) for k in dir(_b)
                     if k not in ("eval", "exec", "compile", "open", "input",
                                  "breakpoint", "help", "globals", "locals",
                                  "vars", "exit", "quit", "__loader__",
                                  "__spec__", "__package__")}
    safe_builtins["__import__"] = _safe_import
    safe_builtins["print"] = _capped_print
    g = {"__builtins__": safe_builtins, "__name__": "spider",
         "__file__": "<spider>"}
    exec(compiled, g)
    cls = g.get("Spider")
    if cls is None:
        raise ValueError("no class Spider defined")
    try:
        spider = cls()
    except TypeError:
        spider = cls(extend)
    if hasattr(spider, "init"):
        _call(spider.init, extend)
    pg = str(args.get("pg", args.get("page", "1")))
    if action == "home":
        data = _call(spider.homeContent, bool(args.get("filter", False)))
        data = _normalize(data) if data is not None else {}
        if (isinstance(data, dict) and "list" not in data and
                args.get("withVideo", True) and
                hasattr(spider, "homeVideoContent")):
            try:
                video = _normalize(_call(spider.homeVideoContent))
                if isinstance(video, dict) and video.get("list"):
                    data["list"] = video["list"]
            except Exception:
                pass
        return data
    if action == "category":
        ext = args.get("extend") if isinstance(args.get("extend"), dict) else {}
        return _normalize(_call(spider.categoryContent,
            str(args.get("tid", args.get("type_id", ""))), pg,
            bool(args.get("filter", False)), ext))
    if action == "detail":
        ids = args.get("ids")
        if ids is None: ids = [args.get("id", "")]
        if not isinstance(ids, list): ids = [ids]
        return _normalize(_call(spider.detailContent, [str(i) for i in ids]))
    if action == "search":
        return _normalize(_call(spider.searchContent,
            str(args.get("key", args.get("wd", ""))),
            bool(args.get("quick", False)), pg))
    if action == "play":
        vip = args.get("vipFlags", args.get("vip_flags", []))
        return _normalize(_call(spider.playerContent,
            str(args.get("flag", "")), str(args.get("id", "")),
            vip if isinstance(vip, list) else []))
    raise ValueError("unknown action")

try:
    _result = {"ok": True, "data": _main()}
except BaseException as _e:
    _lines = []
    for _fr in traceback.extract_tb(_e.__traceback__):
        if _fr.filename == "<spider>":
            _lines.append("line %s" % _fr.lineno)
    _result = {"ok": False,
               "error": ("%s: %s %s" % (type(_e).__name__, _e,
                          ("(" + ", ".join(_lines[-3:]) + ")") if _lines
                          else "")).strip()[:500]}
try:
    signal.setitimer(signal.ITIMER_REAL, 0)
except Exception:
    pass
_REAL_OUT.write(json.dumps(_result, ensure_ascii=False) + "\n")
_REAL_OUT.flush()
os._exit(0)
'''

PY_SELFTEST = '''# PlayBox+ py-spider selftest: POST /api/py-spider with this file as url.
import requests
from base.spider import Spider as BaseSpider
from bs4 import BeautifulSoup

class Spider(BaseSpider):
    def homeContent(self, filter):
        soup = BeautifulSoup("<a class=t href=/v/1>Selftest</a>", "html.parser")
        a = soup.select_one("a.t")
        return {"class": [{"type_id": "1", "type_name": "自测"}],
                "list": [{"vod_id": a.get("href"), "vod_name": a.text,
                          "vod_remarks": "py-spider ok"}]}
    def categoryContent(self, tid, pg, filter, extend):
        return {"list": [{"vod_id": tid, "vod_name": "分类自测"}],
                "page": int(pg), "pagecount": 1, "limit": 20, "total": 1}
    def detailContent(self, ids):
        return {"list": [{"vod_id": ids[0], "vod_name": "详情自测",
                          "vod_play_from": "selftest",
                          "vod_play_url": "第1集$https://example.com/selftest.m3u8"}]}
    def searchContent(self, key, quick, pg="1"):
        r = requests.get("https://example.com/", timeout=8)
        return {"list": [{"vod_id": "s1", "vod_name": key,
                          "vod_remarks": "http %s" % r.status_code}]}
    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "url": id, "header": {"User-Agent": "PlayBox+"}}
'''

if __name__ == "__main__":
    os.makedirs(UPLOADS, exist_ok=True)
    print(f"playbox-admin on {PORT}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
