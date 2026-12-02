// Automated unit tests for KR-MP EdgeOne Pages serverless cloud report API.
// Runs under Node.js 22+ with a faithful mock of EdgeOne Blob / KV bindings.

import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import vm from "node:vm";
import { gzipSync } from "node:zlib";

const root = path.resolve(import.meta.dirname, "..", "cloud_report", "functions");
const loadFn = async (...segs) => import(pathToFileURL(path.join(root, ...segs)).href);

const healthMod = await loadFn("health", "index.js");
const reportMod = await loadFn("report", "index.js");
const reportsListMod = await loadFn("reports", "index.js");
const reportByCodeMod = await loadFn("reports", "[code].js");

function createMockKV() {
  const map = new Map();
  return {
    _map: map,
    async get(k) {
      return map.has(k) ? map.get(k) : null;
    },
    async put(k, v, opts) {
      assert.equal(typeof k, "string");
      assert.equal(typeof v, "string");
      if (opts && opts.expirationTtl !== undefined) {
        assert.ok(opts.expirationTtl >= 60, "expirationTtl must be >= 60");
      }
      map.set(k, v);
    },
    async delete(k) {
      map.delete(k);
    },
    async list({ prefix = "" } = {}) {
      const keys = [];
      for (const k of map.keys()) {
        if (k.startsWith(prefix)) keys.push({ key: k });
      }
      keys.sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : 0));
      return { keys, complete: true };
    },
  };
}

let passed = 0;
async function test(name, fn) {
  await fn();
  passed += 1;
  console.log(`  PASS: ${name}`);
}

const TOKEN = "krmp_secret_admin_token_2026";
const envOk = { ADMIN_TOKEN: TOKEN, RATE_LIMIT_SALT: "unit_test_salt_2026" };

console.log("=== EdgeOne Pages Cloud Report API Tests ===");

// 1. Unbound storage health check (no Blob deployCredential & no KV)
await test("health reports ok=false when neither Blob nor KV is available", async () => {
  delete globalThis.__KR_TEST_BLOB_STORE;
  delete globalThis.KR_REPORTS_KV;
  const res = await healthMod.onRequest({
    request: new Request("https://test.edgeone.app/health"),
    env: {},
  });
  const body = await res.json();
  assert.equal(res.status, 200);
  assert.equal(body.ok, false);
  assert.equal(body.storage, "none");
  assert.equal(body.auth_configured, false);
  assert.equal(res.headers.get("x-content-type-options"), "nosniff");
  assert.equal(res.headers.get("referrer-policy"), "no-referrer");
  assert.equal(res.headers.get("cache-control"), "no-store");
});

// Bind mock Blob store first (primary EdgeOne Makers storage path!)
const kv = createMockKV();
globalThis.__KR_TEST_BLOB_STORE = kv;

// 2. Active Blob store + configured token health check
await test("health reports ok=true, storage='blob', index_mode='prefix', gzip_ok=true", async () => {
  const res = await healthMod.onRequest({
    request: new Request("https://test.edgeone.app/health"),
    env: envOk,
  });
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.report_ok, true);
  assert.equal(body.storage, "blob");
  assert.equal(body.storage_ok, true);
  assert.equal(body.auth_configured, true);
  assert.equal(body.index_mode, "prefix");
  assert.equal(body.gzip_ok, true);
  assert.equal(body.count, 0);
});

// 3. Fail-closed auth when ADMIN_TOKEN is missing or too short (<16)
await test("GET /reports fails closed (503) when ADMIN_TOKEN unset or <16 chars", async () => {
  const r1 = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports"),
    env: {},
  });
  assert.equal(r1.status, 503);

  const r2 = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports"),
    env: { ADMIN_TOKEN: "short_12char" },
  });
  assert.equal(r2.status, 503);
});

await test("GET /reports rejects missing/wrong Bearer token AND rejects URL ?token= (401) with strict CORS & security headers", async () => {
  const r1 = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports"),
    env: envOk,
  });
  assert.equal(r1.status, 401);
  assert.equal(r1.headers.get("access-control-allow-origin"), null, "admin endpoint must NOT emit wildcard CORS");
  assert.equal(r1.headers.get("x-content-type-options"), "nosniff");
  assert.equal(r1.headers.get("cache-control"), "no-store");
  assert.equal(r1.headers.get("referrer-policy"), "no-referrer");

  const r2 = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports", {
      headers: { Authorization: "Bearer wrong_token_here_1234" },
    }),
    env: envOk,
  });
  assert.equal(r2.status, 401);

  // URL ?token= MUST be rejected with 401 even when token is valid!
  const r3 = await reportsListMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports?token=${TOKEN}`),
    env: envOk,
  });
  assert.equal(r3.status, 401);
  const b3 = await r3.json();
  assert.ok(b3.error.includes("Bearer"), "401 message must instruct caller to use Authorization: Bearer");

  // Same for /reports/:code with ?token=
  const r4 = await reportByCodeMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports/R-4K9A?token=${TOKEN}`),
    params: { code: "R-4K9A" },
    env: envOk,
  });
  assert.equal(r4.status, 401);
  assert.equal(r4.headers.get("access-control-allow-origin"), null);
});

// 4. Reject invalid payloads on POST /report (including bad gzip & Zip Bomb 413)
await test("POST /report rejects wrong method, invalid JSON, wrong format, >512KB plain, corrupt gzip, and >1.5MB Zip Bomb (413)", async () => {
  const rMethod = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", { method: "GET" }),
    env: envOk,
  });
  assert.equal(rMethod.status, 405);

  const rBadJson = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", { method: "POST", body: "{not json" }),
    env: envOk,
  });
  assert.equal(rBadJson.status, 400);

  const rWrongFmt = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      body: JSON.stringify({ format: "random-v99" }),
    }),
    env: envOk,
  });
  assert.equal(rWrongFmt.status, 400);

  const rHugePlain = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      body: JSON.stringify({
        format: "kr-mp-report-v1",
        pad: "A".repeat(520 * 1024),
      }),
    }),
    env: envOk,
  });
  assert.equal(rHugePlain.status, 413);

  // Corrupt gzip body -> 400
  const rBadGzip = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: { "Content-Encoding": "gzip", "Content-Type": "application/json" },
      body: new Uint8Array([0x1f, 0x8b, 0x08, 0xff, 0xde, 0xad, 0xbe, 0xef]),
    }),
    env: envOk,
  });
  assert.equal(rBadGzip.status, 400);

  // Zip bomb: 1.7 MB uncompressed JSON compresses to ~3 KB on wire -> MUST reject with 413!
  const bombPlain = JSON.stringify({
    format: "kr-mp-report-v1",
    pad: "B".repeat(1700 * 1024),
  });
  const bombGz = gzipSync(Buffer.from(bombPlain, "utf8"));
  assert.ok(bombGz.byteLength < 16 * 1024, "zip bomb wire size should be tiny");
  const rBomb = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: {
        "Content-Encoding": "gzip",
        "Content-Type": "application/json",
        "eo-connecting-ip": "198.51.100.99",
      },
      body: bombGz,
    }),
    env: envOk,
  });
  assert.equal(rBomb.status, 413, "zip bomb >1.5MB decompressed MUST be rejected with 413");
});

// 5. Upload valid plain JSON envelope + verify lock-free idx/ & hourly salted rl/ keys
let uploadedCode = "";
await test("POST /report accepts plain { note, report }, writes idx/<revTs>_<code>.json & rl/<hour>/<saltedHash>", async () => {
  const sampleReport = {
    format: "kr-mp-report-v1",
    reason: "desync",
    env: { mod_version: "2.5.12", os: "Windows", is_android: false },
    match: { pid: 1, seed: 55123, level_idx: 101, level_name: "1代 第1关", desync: { tick: 960 } },
    _summary: { fingerprint: "DESYNC:101:enemy", fp_hash: "11223344", desync_first_sub: "enemy", severity: "error" },
    logs: ["[BOOT] ok"],
  };
  const res = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "eo-connecting-ip": "203.0.113.42",
      },
      body: JSON.stringify({ note: "测试樱花不同步\n第二行", report: sampleReport }),
    }),
    env: envOk,
  });
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.compressed, false);
  assert.match(body.code, /^R-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{4}$/);
  assert.ok(body.bytes > 100);
  uploadedCode = body.code;

  // Verify NO shared index/list.json written, independent idx/ written, hourly rl/ written, NO raw IP stored
  assert.equal(kv._map.has("index/list.json"), false, "shared mutable index/list.json must not be created");
  const idxKeys = [...kv._map.keys()].filter((k) => k.startsWith("idx/"));
  const rlKeys = [...kv._map.keys()].filter((k) => k.startsWith("rl/"));
  assert.equal(idxKeys.length, 1);
  assert.match(idxKeys[0], new RegExp(`^idx/\\d{13}_${uploadedCode}\\.json$`));
  assert.equal(rlKeys.length, 1);
  assert.match(rlKeys[0], /^rl\/\d+\/[0-9a-f]{16}$/);
  for (const k of kv._map.keys()) {
    assert.ok(!k.includes("203.0.113.42"), "raw player IP must not be stored in storage keys");
  }
});

// 6. Gzip compressed upload (>512 KB uncompressed, <50 KB compressed!) succeeds cleanly
let gzippedCode = "";
await test("POST /report accepts Content-Encoding: gzip (700KB uncompressed -> tiny wire payload)", async () => {
  const bigReport = {
    format: "kr-mp-report-v1",
    reason: "desync",
    env: { mod_version: "2.5.12", os: "Android", is_android: true },
    match: { pid: 2, seed: 55123, level_idx: 101, level_name: "1代 第1关", desync: { tick: 3600 } },
    _summary: { fingerprint: "DESYNC:101:proj", desync_first_sub: "proj", severity: "error" },
    blackbox: {
      cfg: { level_idx: 101, seed: 55123 },
      turns: Array.from({ length: 1200 }, (_, i) => ({ t: i, p1: [{ op: "move", wx: 100 + (i % 50), wy: 200 }] })),
      pad: "LONG_MATCH_DATA_".repeat(40000),
    },
  };
  const plain = JSON.stringify({ note: "长局Gzip上传测试", report: bigReport });
  assert.ok(Buffer.byteLength(plain, "utf8") > 650 * 1024, "uncompressed payload should exceed 650KB");
  const gz = gzipSync(Buffer.from(plain, "utf8"));
  assert.ok(gz.byteLength < 64 * 1024, "gzipped payload should shrink dramatically");

  const res = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: {
        "Content-Type": "application/json; charset=UTF-8",
        "Content-Encoding": "gzip",
        "eo-connecting-ip": "198.51.100.22",
      },
      body: gz,
    }),
    env: envOk,
  });
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.compressed, true);
  assert.ok(body.wire_bytes === gz.byteLength);
  assert.ok(body.bytes > 650 * 1024);
  gzippedCode = body.code;

  // Fetch back & verify opening turn t=0 is completely intact!
  const fetchRes = await reportByCodeMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports/${gzippedCode}`, {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    params: { code: gzippedCode },
    env: envOk,
  });
  assert.equal(fetchRes.status, 200);
  const doc = await fetchRes.json();
  assert.equal(doc.blackbox.turns.length, 1200);
  assert.equal(doc.blackbox.turns[0].t, 0);
  assert.equal(doc.ticket.note, "长局Gzip上传测试");
});

// 7. Concurrent 1P & 2P simultaneous uploads NEVER lose tickets (lock-free prefix index!)
let p1ConcurrentCode = "";
let p2ConcurrentCode = "";
await test("Concurrent 1P+2P POST /report uploads both persist with zero index clobbering", async () => {
  const mkReq = (pid, ip) =>
    reportMod.onRequest({
      request: new Request("https://test.edgeone.app/report", {
        method: "POST",
        headers: { "Content-Type": "application/json", "eo-connecting-ip": ip },
        body: JSON.stringify({
          note: `concurrent_p${pid}`,
          report: {
            format: "kr-mp-report-v1",
            reason: "desync",
            env: { mod_version: "2.5.12", os: "Windows" },
            match: { pid, level_idx: 105, seed: 99999 },
          },
        }),
      }),
      env: envOk,
    });

  const [r1, r2] = await Promise.all([mkReq(1, "198.51.100.31"), mkReq(2, "198.51.100.32")]);
  assert.equal(r1.status, 200);
  assert.equal(r2.status, 200);
  const b1 = await r1.json();
  const b2 = await r2.json();
  assert.notEqual(b1.code, b2.code);
  p1ConcurrentCode = b1.code;
  p2ConcurrentCode = b2.code;

  const listRes = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports?limit=20", {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    env: envOk,
  });
  assert.equal(listRes.status, 200);
  const listBody = await listRes.json();
  const codes = new Set(listBody.reports.map((x) => x.code));
  assert.ok(codes.has(uploadedCode), "first uploaded code present");
  assert.ok(codes.has(gzippedCode), "gzipped uploaded code present");
  assert.ok(codes.has(p1ConcurrentCode), "concurrent P1 code present");
  assert.ok(codes.has(p2ConcurrentCode), "concurrent P2 code present");
});

// 8. GET /reports lists aligned Diagnostics 2.0 metadata & merges legacy index/list.json fallback
await test("GET /reports exposes ver/arch/fingerprint/note and merges legacy index/list.json cleanly", async () => {
  // Seed a legacy pre-upgrade ticket into index/list.json
  kv._map.set("index/list.json", JSON.stringify([
    { code: "R-OLD1", filename: "R-OLD1.json", mod_ver: "2.5.11", reason: "legacy", bytes: 512, received_at: "2026-11-01" },
  ]));

  const res = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports?limit=20", {
      headers: {
        Authorization: `Bearer ${TOKEN}`,
        Origin: "https://admin.example.com",
      },
    }),
    env: { ...envOk, ALLOWED_ORIGIN: "https://admin.example.com" },
  });
  assert.equal(res.status, 200);
  assert.equal(res.headers.get("access-control-allow-origin"), "https://admin.example.com");
  assert.equal(res.headers.get("vary"), "Origin");

  const body = await res.json();
  assert.equal(body.index_mode, "prefix");
  const winItem = body.reports.find((x) => x.code === uploadedCode);
  assert.ok(winItem);
  assert.equal(winItem.desync_tick, 960);
  assert.equal(winItem.fingerprint, "DESYNC:101:enemy");
  assert.equal(winItem.desync_first_sub, "enemy");
  assert.equal(winItem.note, "测试樱花不同步 第二行");
  assert.equal(winItem.ver, "2.5.12");
  assert.equal(winItem.arch, "x86_64");

  const andItem = body.reports.find((x) => x.code === gzippedCode);
  assert.ok(andItem);
  assert.equal(andItem.arch, "arm64");

  const legacyItem = body.reports.find((x) => x.code === "R-OLD1");
  assert.ok(legacyItem, "legacy index/list.json ticket merged cleanly");
  kv._map.delete("index/list.json");
});

await test("GET /reports/:code and GET /reports?code=... require Bearer header and return full report", async () => {
  const shortCode = uploadedCode.slice(2).toLowerCase();
  const res = await reportByCodeMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports/${shortCode}`, {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    params: { code: shortCode },
    env: envOk,
  });
  assert.equal(res.status, 200);
  assert.equal(res.headers.get("access-control-allow-origin"), null);
  const doc = await res.json();
  assert.equal(doc.format, "kr-mp-report-v1");
  assert.equal(doc.ticket.code, uploadedCode);
  assert.equal(doc.ticket.note, "测试樱花不同步 第二行");

  const resQ = await reportsListMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports?code=${uploadedCode}`, {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    env: envOk,
  });
  assert.equal(resQ.status, 200);
  const docQ = await resQ.json();
  assert.equal(docQ.ticket.code, uploadedCode);
});

// 9. Rate limiting (8/hour per IP -> 9th returns 429)
await test("POST /report enforces 8 uploads/hour per IP (9th returns 429)", async () => {
  for (let i = 2; i <= 8; i++) {
    const r = await reportMod.onRequest({
      request: new Request("https://test.edgeone.app/report", {
        method: "POST",
        headers: { "eo-connecting-ip": "203.0.113.42" },
        body: JSON.stringify({ format: "kr-mp-report-v1", reason: "test_" + i }),
      }),
      env: envOk,
    });
    assert.equal(r.status, 200, `upload #${i} should succeed`);
  }
  const r9 = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: { "eo-connecting-ip": "203.0.113.42" },
      body: JSON.stringify({ format: "kr-mp-report-v1", reason: "test_9" }),
    }),
    env: envOk,
  });
  assert.equal(r9.status, 429);

  // Different IP is still allowed
  const rOtherIp = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: { "eo-connecting-ip": "198.51.100.7" },
      body: JSON.stringify({ format: "kr-mp-report-v1", reason: "other_ip" }),
    }),
    env: envOk,
  });
  assert.equal(rOtherIp.status, 200);
});

// 10. DELETE /reports/:code cleans both reports/<code>.json and idx/<revTs>_<code>.json
await test("DELETE /reports/:code removes report blob and its idx/ prefix entry", async () => {
  const res = await reportByCodeMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports/${uploadedCode}`, {
      method: "DELETE",
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    params: { code: uploadedCode },
    env: envOk,
  });
  assert.equal(res.status, 200);

  const resGet = await reportByCodeMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports/${uploadedCode}`, {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    params: { code: uploadedCode },
    env: envOk,
  });
  assert.equal(resGet.status, 404);

  // Malformed percent-encoding in :code must return 400 (never 500 URIError)
  const resBadUri = await reportByCodeMod.onRequest({
    request: new Request("https://test.edgeone.app/reports/%E0%A4%A", {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    params: { code: "%E0%A4%A" },
    env: envOk,
  });
  assert.equal(resBadUri.status, 400);

  const leftoverIdx = [...kv._map.keys()].filter((k) => k.endsWith(`_${uploadedCode}.json`));
  assert.equal(leftoverIdx.length, 0, "idx/ entry must be deleted along with report");
});

// 11. Maintenance cleanup: rolling 200-report cap & expired rl/<oldHour>/ bucket GC
await test("Rolling cleanup trims >200 reports from tail and purges expired rl/ hour buckets", async () => {
  const gcKv = createMockKV();
  globalThis.__KR_TEST_BLOB_STORE = gcKv;

  // Seed 203 synthetic older idx/ + reports/ entries (larger revTs = older!)
  for (let i = 0; i < 203; i++) {
    const code = "R-A" + String(i).padStart(3, "0");
    const revTs = String(9000000000000 + i).padStart(13, "0");
    gcKv._map.set(`idx/${revTs}_${code}.json`, JSON.stringify({ code }));
    gcKv._map.set(`reports/${code}.json`, JSON.stringify({ format: "kr-mp-report-v1" }));
  }
  // Seed expired hourly rate-limit bucket from long ago
  gcKv._map.set("rl/100000/deadbeef12345678", JSON.stringify([1000]));

  const res = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: { "eo-connecting-ip": "198.51.100.88" },
      body: JSON.stringify({ format: "kr-mp-report-v1", reason: "gc_trigger" }),
    }),
    env: { ...envOk, FORCE_CLEANUP: "1" },
  });
  assert.equal(res.status, 200);

  const remainIdx = [...gcKv._map.keys()].filter((k) => k.startsWith("idx/"));
  const remainRep = [...gcKv._map.keys()].filter((k) => k.startsWith("reports/"));
  assert.equal(remainIdx.length, 200, "idx/ entries capped cleanly to 200");
  assert.equal(remainRep.length, 200, "evicted tail report blobs removed too");
  assert.equal(gcKv._map.has("rl/100000/deadbeef12345678"), false, "expired rl/ hour bucket purged");
});

// 12. KV fallback when Blob environment is unavailable (both globalThis and context.env)
await test("Falls back cleanly to KV when Blob deployCredential is absent", async () => {
  delete globalThis.__KR_TEST_BLOB_STORE;
  delete globalThis.KR_REPORTS_KV;
  const kv2 = createMockKV();
  const res = await healthMod.onRequest({
    request: new Request("https://test.edgeone.app/health"),
    env: { ADMIN_TOKEN: TOKEN, KR_REPORTS_KV: kv2 },
  });
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.storage, "kv");
  assert.equal(body.storage_ok, true);
  assert.equal(body.index_mode, "prefix");
});

// 13. EdgeOne runtime quirk: request.body.getReader() yields raw ArrayBuffer chunks (plain + gzip + proxy pre-decompressed)
await test("Handles EdgeOne raw ArrayBuffer stream chunks (plain, gzip, and proxy-decompressed)", async () => {
  const abKv = createMockKV();
  globalThis.__KR_TEST_BLOB_STORE = abKv;
  const makeAbRequest = (u8, headers) => ({
    method: "POST",
    headers: new Headers(headers),
    body: {
      getReader() {
        let sent = false;
        return {
          async read() {
            if (sent) return { done: true, value: undefined };
            sent = true;
            // Raw ArrayBuffer (not Uint8Array) — reproduces EdgeOne runtime behavior!
            return { done: false, value: u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength) };
          },
          async cancel() {},
          releaseLock() {},
        };
      },
    },
  });

  const plainBytes = new TextEncoder().encode(JSON.stringify({
    note: "edgeone arraybuffer plain",
    report: { format: "kr-mp-report-v1", reason: "ab_plain" },
  }));
  const rPlain = await reportMod.onRequest({
    request: makeAbRequest(plainBytes, { "content-type": "application/json", "eo-connecting-ip": "198.51.100.91" }),
    env: envOk,
  });
  assert.equal(rPlain.status, 200);

  const gzBytes = new Uint8Array(gzipSync(Buffer.from(JSON.stringify({
    note: "edgeone arraybuffer gzip",
    report: { format: "kr-mp-report-v1", reason: "ab_gzip" },
  }))));
  const rGz = await reportMod.onRequest({
    request: makeAbRequest(gzBytes, {
      "content-type": "application/json",
      "content-encoding": "gzip",
      "eo-connecting-ip": "198.51.100.92",
    }),
    env: envOk,
  });
  assert.equal(rGz.status, 200);

  // Proxy transparently pre-decompressed Content-Encoding: gzip into plain JSON bytes
  const rPre = await reportMod.onRequest({
    request: makeAbRequest(plainBytes, {
      "content-type": "application/json",
      "content-encoding": "gzip",
      "eo-connecting-ip": "198.51.100.93",
    }),
    env: envOk,
  });
  assert.equal(rPre.status, 200);
});

// 14. P1-8: GET /reports enriches crash_loc, env_noise, match_seed, level_idx, pid, mode, etc. + legacy fallback
await test("GET /reports exposes full P1-8 triage metadata (crash_loc, env_noise, match_seed, mode, pid) with legacy fallback", async () => {
  const p18Kv = createMockKV();
  globalThis.__KR_TEST_BLOB_STORE = p18Kv;

  // Upload a crash report with crash_loc + env_noise=true + sakura mode
  const rCrash = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: { "Content-Type": "application/json", "eo-connecting-ip": "198.51.100.201" },
      body: JSON.stringify({
        note: "崩溃测试备注",
        report: {
          format: "kr-mp-report-v1",
          reason: "crash",
          env: { mod_version: "2.5.13", os: "Windows", is_android: false },
          integrity: { status: "modified", modified: ["kr_mp/coop.lua(ABCD123456)"], missing: [] },
          network: { mode: "sakura", peer_mod_ver: "2.5.13", peer_os: "Windows" },
          match: { pid: 1, seed: 882244, level_idx: 59, level_name: "L59", net_mode: "sakura" },
          crash: { traceback: "kr_mp/coop.lua:519: attempt to index field 'gold' (a nil value)" },
          _summary: {
            fingerprint: "ENV_NOISE:CRASH:coop.lua:nil_index:gold",
            fp_hash: "AABBCCDD",
            crash_loc: "coop.lua:519",
            env_noise: true,
            env_noise_reason: "modified_client_files",
            severity: "critical",
          },
        },
      }),
    }),
    env: envOk,
  });
  assert.equal(rCrash.status, 200);
  const crashBody = await rCrash.json();

  // Upload matching 1P + 2P cross-arch DESYNC reports sharing match_seed + level_idx
  const rP1 = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      headers: { "Content-Type": "application/json", "eo-connecting-ip": "198.51.100.202" },
      body: JSON.stringify({
        note: "1P 电脑端",
        report: {
          format: "kr-mp-report-v1",
          reason: "desync",
          env: { mod_version: "2.5.13", os: "Windows", is_android: false },
          network: { mode: "online", peer_mod_ver: "2.5.13", peer_os: "Android" },
          match: { pid: 1, seed: 771133, level_idx: 101, level_name: "1代 第1关", desync: { tick: 1800 } },
          _summary: {
            fingerprint: "DESYNC_XARCH:L101:enemy",
            desync_first_sub: "enemy",
            env_noise: false,
            severity: "critical",
          },
        },
      }),
    }),
    env: envOk,
  });
  assert.equal(rP1.status, 200);
  const p1Body = await rP1.json();

  // Seed sparse legacy report in index/list.json missing modern fields + a malformed traversal code
  p18Kv._map.set("index/list.json", JSON.stringify([
    { code: "R-LEG1", mod_ver: "2.4.0", reason: "old_manual", received_at: "2026-09-01 10:00:00 +08:00" },
    { code: "../secret", mod_ver: "2.4.0", reason: "bad_code" },
  ]));
  let badKeyRequested = false;
  const origGet = p18Kv.get.bind(p18Kv);
  p18Kv.get = async (k) => {
    if (String(k).includes("..")) badKeyRequested = true;
    return origGet(k);
  };

  const listRes = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports?limit=50", {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    env: envOk,
  });
  assert.equal(listRes.status, 200);
  assert.equal(badKeyRequested, false, "hydrateReportItems must validate item.code via normalizeCode() before store.get");
  const listData = await listRes.json();

  const crashItem = listData.reports.find((x) => x.code === crashBody.code);
  assert.ok(crashItem);
  assert.equal(crashItem.crash_loc, "coop.lua:519");
  assert.equal(crashItem.env_noise, true);
  assert.equal(crashItem.match_seed, 882244);
  assert.equal(crashItem.level_idx, 59);
  assert.equal(crashItem.pid, 1);
  assert.equal(crashItem.mode, "sakura");
  assert.equal(crashItem.fingerprint, "ENV_NOISE:CRASH:coop.lua:nil_index:gold");
  assert.equal(crashItem.ver, "2.5.13");
  assert.equal(crashItem.arch, "x86_64");
  assert.equal(crashItem.note, "崩溃测试备注");
  assert.ok(crashItem.received_at.length > 0);

  const p1Item = listData.reports.find((x) => x.code === p1Body.code);
  assert.ok(p1Item);
  assert.equal(p1Item.env_noise, false);
  assert.equal(p1Item.match_seed, 771133);
  assert.equal(p1Item.level_idx, 101);
  assert.equal(p1Item.pid, 1);
  assert.equal(p1Item.mode, "online");
  assert.equal(p1Item.desync_tick, 1800);
  assert.equal(p1Item.desync_first_sub, "enemy");
  assert.equal(p1Item.fingerprint, "DESYNC_XARCH:L101:enemy");

  const legItem = listData.reports.find((x) => x.code === "R-LEG1");
  assert.ok(legItem, "legacy item present with graceful fallback defaults");
  assert.equal(legItem.crash_loc, "");
  assert.equal(legItem.env_noise, false);
  assert.equal(legItem.match_seed, 0);
  assert.equal(legItem.level_idx, 0);
  assert.equal(legItem.pid, 0);
  assert.equal(legItem.mode, "");
  assert.equal(legItem.desync_tick, 0);
  assert.equal(legItem.desync_first_sub, "");
  assert.equal(legItem.fingerprint, "");
  assert.equal(legItem.ver, "2.4.0");
  assert.equal(legItem.arch, "");
  assert.equal(legItem.note, "");
  assert.equal(legItem.received_at, "2026-09-01 10:00:00 +08:00");
});

// 15. P1-8: /reports strictly rejects write methods (no write endpoints added!)
await test("GET /reports strictly rejects POST/PUT/DELETE with 405 (read-only contract)", async () => {
  for (const method of ["POST", "PUT", "PATCH", "DELETE"]) {
    const res = await reportsListMod.onRequest({
      request: new Request("https://test.edgeone.app/reports", {
        method,
        headers: { Authorization: `Bearer ${TOKEN}` },
      }),
      env: envOk,
    });
    assert.equal(res.status, 405, `/reports must reject ${method} with 405`);
  }
});

// 16. P1-8: Static security, zero-CDN, Modern Web Baseline & syntax verification of cloud_report/index.html
await test("cloud_report/index.html passes strict XSS/CSP/zero-CDN/Modern Web Baseline & JS syntax checks", async () => {
  const htmlPath = path.resolve(import.meta.dirname, "..", "cloud_report", "index.html");
  const rawBytes = fs.readFileSync(htmlPath);
  assert.equal(
    rawBytes[0] === 0xef && rawBytes[1] === 0xbb && rawBytes[2] === 0xbf,
    false,
    "index.html must be UTF-8 without BOM"
  );
  const html = rawBytes.toString("utf8");

  // Forbidden HarmonyOS-missing checkmark U+2713
  assert.equal(html.includes("\u2713"), false, "index.html must not contain U+2713 checkmark (use U+221A)");

  // Strict CSP meta tag
  assert.match(html, /<meta\s+http-equiv="Content-Security-Policy"/i, "must define strict CSP meta tag");
  assert.match(html, /default-src\s+'none'/i, "CSP must start with default-src 'none'");
  assert.match(html, /connect-src\s+'self'/i, "CSP must restrict connect-src to 'self'");
  assert.match(html, /object-src\s+'none'/i, "CSP must block object-src");
  assert.match(html, /base-uri\s+'none'/i, "CSP must lock base-uri");

  // Zero dangerous DOM/eval sinks & zero inline JS event attributes
  assert.equal(/\binnerHTML\b/i.test(html), false, "must NOT use innerHTML anywhere");
  assert.equal(/\bouterHTML\b/i.test(html), false, "must NOT use outerHTML anywhere");
  assert.equal(/\binsertAdjacentHTML\b/i.test(html), false, "must NOT use insertAdjacentHTML anywhere");
  assert.equal(/\bdocument\.write\b/i.test(html), false, "must NOT use document.write anywhere");
  assert.equal(/\beval\s*\(/i.test(html), false, "must NOT call eval()");
  assert.equal(/\bnew\s+Function\s*\(/i.test(html), false, "must NOT call new Function()");
  assert.equal(/\son(?:click|change|input|submit|load|error)\s*=/i.test(html), false, "must NOT use inline DOM event handler attributes");

  // Zero localStorage persistence & zero URL ?token= auth
  assert.equal(/\blocalStorage\b/.test(html), false, "must NOT store tokens in localStorage");
  assert.equal(/\?token=/.test(html), false, "must NOT pass token via URL query ?token=");
  assert.match(html, /Authorization["']?\s*,\s*["']Bearer\s+/, "must authenticate via Authorization: Bearer header");

  // Zero external CDN / third-party URLs
  assert.equal(/https?:\/\//i.test(html), false, "must NOT load external CDN or remote URLs (zero-CDN domestic instant load)");

  // Modern Web Baseline features required by P1-8 & Modern Web Guidance
  assert.match(html, /<dialog\b[^>]*>/i, "must use native <dialog>");
  assert.match(html, /closedby="any"/i, "must use declarative closedby='any' on modal dialogs");
  assert.match(html, /overscroll-behavior:\s*contain/i, "must contain dialog scroll chaining via overscroll-behavior: contain");
  assert.match(html, /color-scheme:\s*light dark/i, "must declare color-scheme: light dark");
  assert.match(html, /light-dark\s*\(/i, "must use native light-dark() color function");
  assert.match(html, /container-type:\s*inline-size/i, "must declare container-type: inline-size");
  assert.match(html, /@container\s*\(/i, "must use CSS @container queries");
  assert.match(html, /content-visibility:\s*auto/i, "must use content-visibility: auto for list performance");
  assert.match(html, /contain-intrinsic-size:/i, "must pair content-visibility: auto with contain-intrinsic-size");
  assert.match(html, /prefers-reduced-motion/i, "must respect prefers-reduced-motion accessibility");
  assert.match(html, /\.textContent\b/, "must render dynamic text safely via textContent");
  assert.match(html, /document\.createElement\s*\(/, "must construct DOM safely via createElement");

  // Validate inline <script> compiles cleanly with zero syntax errors
  const scripts = [...html.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/gi)];
  assert.ok(scripts.length >= 1, "index.html must contain inline script");
  for (let i = 0; i < scripts.length; i++) {
    new vm.Script(scripts[i][1], { filename: `cloud_report/index.html#script-${i}` });
  }
});

console.log(`ALL ${passed}/${passed} EDGEONE CLOUD REPORT TESTS PASSED!`);
