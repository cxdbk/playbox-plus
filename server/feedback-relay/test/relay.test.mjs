// Local checks with a stubbed Telegram upstream:
//   node --test test/
import test from "node:test";
import assert from "node:assert/strict";
import worker, { photoKind, chunks } from "../src/index.js";

const ENV = { TG_BOT_TOKEN: "TESTTOKEN", TG_CHAT_ID: "42" };
let tgCalls = [];

function stubTelegram(ok = true) {
  tgCalls = [];
  globalThis.fetch = async (url, init) => {
    tgCalls.push({ url: String(url), body: init.body });
    return new Response(JSON.stringify({ ok }), {
      headers: { "content-type": "application/json" },
    });
  };
}

function post(form, env = ENV) {
  return worker.fetch(
    new Request("https://relay.example/feedback", {
      method: "POST",
      body: form,
      headers: { "cf-connecting-ip": "1.2.3.4" },
    }),
    env,
  );
}

const JPEG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);

test("photoKind by magic bytes", () => {
  assert.equal(photoKind(JPEG), "image/jpeg");
  assert.equal(photoKind(new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0, 0, 0, 0])), "image/png");
  assert.equal(photoKind(new Uint8Array([1, 2, 3, 4])), null);
});

test("chunks respect limit", () => {
  const parts = chunks("字".repeat(9000));
  assert.equal(parts.length, 3);
  assert.equal(parts.join("").length, 9000);
});

test("text-only forwards to sendMessage, token not in response", async () => {
  stubTelegram();
  const form = new FormData();
  form.set("text", "你好");
  const res = await post(form);
  assert.equal(res.status, 200);
  assert.equal(tgCalls.length, 1);
  assert.match(tgCalls[0].url, /\/sendMessage$/);
  assert.equal(tgCalls[0].body.get("chat_id"), "42");
  assert.doesNotMatch(await res.text(), /TESTTOKEN/);
});

test("photo with short text goes as caption", async () => {
  stubTelegram();
  const form = new FormData();
  form.set("text", "截图");
  form.set("photo", new Blob([JPEG], { type: "image/jpeg" }), "f.jpg");
  const res = await post(form);
  assert.equal(res.status, 200);
  assert.equal(tgCalls.length, 1);
  assert.match(tgCalls[0].url, /\/sendPhoto$/);
  assert.equal(tgCalls[0].body.get("caption"), "截图");
});

test("rejects empty, honeypot, fake photo, unconfigured", async () => {
  stubTelegram();
  assert.equal((await post(new FormData())).status, 400);
  const honey = new FormData();
  honey.set("text", "x");
  honey.set("website", "spam");
  assert.equal((await post(honey)).status, 400);
  const fake = new FormData();
  fake.set("photo", new Blob([new Uint8Array([1, 2, 3])]), "f.jpg");
  assert.equal((await post(fake)).status, 400);
  const form = new FormData();
  form.set("text", "x");
  assert.equal((await post(form, {})).status, 503);
  assert.equal(tgCalls.length, 0);
});

test("rate limiter blocks", async () => {
  stubTelegram();
  const env = {
    ...ENV,
    FEEDBACK_LIMITER: { limit: async () => ({ success: false }) },
  };
  const form = new FormData();
  form.set("text", "x");
  assert.equal((await post(form, env)).status, 429);
  assert.equal(tgCalls.length, 0);
});

test("health and 404", async () => {
  const health = await worker.fetch(
    new Request("https://relay.example/health"), ENV);
  assert.equal(health.status, 200);
  const missing = await worker.fetch(
    new Request("https://relay.example/nope"), ENV);
  assert.equal(missing.status, 404);
});

test("category is labelled, log forwarded as document and re-redacted", async () => {
  stubTelegram();
  const form = new FormData();
  form.set("text", "想要新功能");
  form.set("category", "feature");
  form.set("log", new Blob(
    ["line token=abc123 123456789:AAEabcdefghijklmnopqrstuvwxyz0123456789 end"],
    { type: "text/plain" }), "playbox-log.txt");
  const res = await post(form);
  assert.equal(res.status, 200);
  assert.equal(tgCalls.length, 2);
  assert.match(tgCalls[0].url, /\/sendMessage$/);
  assert.match(tgCalls[0].body.get("text"), /^【功能建议】/);
  assert.match(tgCalls[1].url, /\/sendDocument$/);
  const doc = await tgCalls[1].body.get("document").text();
  assert.doesNotMatch(doc, /abc123/);
  assert.doesNotMatch(doc, /AAEabcdefghijklmnopqrstuvwxyz/);
});

test("bug category not duplicated when app already labelled", async () => {
  stubTelegram();
  const form = new FormData();
  form.set("text", "【Bug】PlayBox+ 反馈 闪退");
  form.set("category", "bug");
  assert.equal((await post(form)).status, 200);
  assert.equal(tgCalls[0].body.get("text"), "【Bug】PlayBox+ 反馈 闪退");
});
