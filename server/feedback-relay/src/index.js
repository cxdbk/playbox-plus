// PlayBox+ feedback relay (Cloudflare Worker, free tier).
//
// The Telegram bot token lives ONLY here, as a Worker secret
// (TG_BOT_TOKEN / TG_CHAT_ID via `wrangler secret put`). It is
// never in the app, never in this repo, and never in a response.
// The app only knows this Worker's public URL; reverse-engineering
// the app yields that URL, not the token.
//
// Abuse controls (the URL is public by design):
//   - per-IP rate limit + a global rate limit (wrangler.toml
//     [[ratelimits]] bindings; period is 10s or 60s on Cloudflare)
//   - POST /feedback only, multipart form: text + optional photo
//   - size caps, photo magic-byte check, honeypot field
//   - no CORS: native app only, browsers get nothing useful
//
// Responses are JSON {ok:true} / {ok:false,error:"..."} with
// generic messages; upstream Telegram details are not echoed.

const MAX_BODY_BYTES = 8 * 1024 * 1024; // text + photo + overhead
const MAX_PHOTO_BYTES = 5 * 1024 * 1024;
const MAX_TEXT_CHARS = 8000;
const MAX_LOG_BYTES = 1024 * 1024;
const CATEGORIES = { bug: "Bug", feature: "功能建议" };
const TG_CAPTION_LIMIT = 1024;
const TG_MESSAGE_LIMIT = 4000;

function json(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}

function fail(status, error) {
  return json(status, { ok: false, error });
}

// JPEG / PNG / WebP only, by magic bytes (not the claimed type).
export function photoKind(bytes) {
  if (bytes.length >= 3 &&
      bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "image/jpeg";
  }
  if (bytes.length >= 8 &&
      bytes[0] === 0x89 && bytes[1] === 0x50 &&
      bytes[2] === 0x4e && bytes[3] === 0x47) {
    return "image/png";
  }
  if (bytes.length >= 12 &&
      bytes[0] === 0x52 && bytes[1] === 0x49 &&
      bytes[2] === 0x46 && bytes[3] === 0x46 &&
      bytes[8] === 0x57 && bytes[9] === 0x45 &&
      bytes[10] === 0x42 && bytes[11] === 0x50) {
    return "image/webp";
  }
  return null;
}

export function chunks(text, limit = TG_MESSAGE_LIMIT) {
  if (text.length <= limit) return [text];
  const parts = [];
  for (let i = 0; i < text.length; i += limit) {
    parts.push(text.slice(i, i + limit));
  }
  return parts;
}

// Defense in depth: the app already redacts its log, but scrub
// token-shaped strings again before forwarding.
export function redactLog(text) {
  return text
    .replace(/\b\d{8,}:[A-Za-z0-9_-]{30,}\b/g, "[redacted-token]")
    .replace(/(authorization|cookie|password|token)\s*[:=]\s*\S+/gi,
             "$1=[redacted]")
    .replace(/bearer\s+\S+/gi, "bearer [redacted]");
}

export function categoryLabel(raw) {
  return CATEGORIES[String(raw || "").toLowerCase()] || null;
}

async function telegram(env, method, form) {
  const res = await fetch(
    `https://api.telegram.org/bot${env.TG_BOT_TOKEN}/${method}`,
    { method: "POST", body: form },
  );
  let reply = null;
  try { reply = await res.json(); } catch { /* handled below */ }
  return Boolean(reply && reply.ok);
}

async function sendText(env, text) {
  for (const part of chunks(text)) {
    const form = new FormData();
    form.set("chat_id", env.TG_CHAT_ID);
    form.set("text", part);
    if (!(await telegram(env, "sendMessage", form))) return false;
  }
  return true;
}

async function sendPhoto(env, photo, mime, caption) {
  const form = new FormData();
  form.set("chat_id", env.TG_CHAT_ID);
  form.set("photo", new Blob([photo], { type: mime }), "feedback.jpg");
  if (caption) form.set("caption", caption);
  return telegram(env, "sendPhoto", form);
}

async function sendLog(env, logText) {
  const form = new FormData();
  form.set("chat_id", env.TG_CHAT_ID);
  form.set("document",
           new Blob([logText], { type: "text/plain; charset=utf-8" }),
           "playbox-log.txt");
  form.set("caption", "PlayBox+ 日志(已脱敏)");
  return telegram(env, "sendDocument", form);
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === "GET" && url.pathname === "/health") {
      return json(200, { ok: true });
    }
    if (url.pathname !== "/feedback") return fail(404, "not found");
    if (request.method !== "POST") return fail(405, "method not allowed");
    if (!env.TG_BOT_TOKEN || !env.TG_CHAT_ID) {
      return fail(503, "relay not configured");
    }

    // Rate limits: per client IP, then a global ceiling so a
    // distributed flood still cannot burn the bot's quota.
    const ip = request.headers.get("cf-connecting-ip") || "unknown";
    if (env.FEEDBACK_LIMITER) {
      const { success } = await env.FEEDBACK_LIMITER.limit({ key: ip });
      if (!success) return fail(429, "too many requests, try later");
    }
    if (env.FEEDBACK_GLOBAL_LIMITER) {
      const { success } =
        await env.FEEDBACK_GLOBAL_LIMITER.limit({ key: "global" });
      if (!success) return fail(429, "too many requests, try later");
    }

    const length = Number(request.headers.get("content-length") || 0);
    if (length > MAX_BODY_BYTES) return fail(413, "too large");

    let form;
    try {
      form = await request.formData();
    } catch {
      return fail(400, "expected multipart form");
    }

    // Honeypot: real app never fills this; form-scraping bots do.
    if (form.get("website")) return fail(400, "bad request");

    const label = categoryLabel(form.get("category"));
    let text = String(form.get("text") || "").trim();
    if (label && !text.startsWith("【" + label + "】")) {
      text = "【" + label + "】" + (text ? "\n" + text : "");
    }
    if (text.length > MAX_TEXT_CHARS) return fail(413, "text too long");

    let photo = null;
    let mime = null;
    const file = form.get("photo");
    if (file && typeof file === "object" && file.size > 0) {
      if (file.size > MAX_PHOTO_BYTES) return fail(413, "photo too large");
      photo = new Uint8Array(await file.arrayBuffer());
      mime = photoKind(photo);
      if (!mime) return fail(400, "photo must be jpeg/png/webp");
    }

    let logText = null;
    const logFile = form.get("log");
    if (logFile && typeof logFile === "object" && logFile.size > 0) {
      if (logFile.size > MAX_LOG_BYTES) {
        return fail(413, "log too large");
      }
      const raw = await logFile.text();
      if (raw.includes("\u0000")) return fail(400, "log must be text");
      logText = redactLog(raw);
    }

    if (!text && !photo && !logText) {
      return fail(400, "empty feedback");
    }

    try {
      if (photo && text.length <= TG_CAPTION_LIMIT) {
        if (!(await sendPhoto(env, photo, mime, text || null))) {
          return fail(502, "upstream failed");
        }
      } else {
        if (text && !(await sendText(env, text))) {
          return fail(502, "upstream failed");
        }
        if (photo && !(await sendPhoto(env, photo, mime, null))) {
          return fail(502, "upstream failed");
        }
      }
      if (logText && !(await sendLog(env, logText))) {
        return fail(502, "upstream failed");
      }
    } catch {
      return fail(502, "upstream failed");
    }
    return json(200, { ok: true });
  },
};
