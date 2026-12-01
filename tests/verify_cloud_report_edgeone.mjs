// Automated unit tests for KR-MP EdgeOne Pages serverless cloud report API.
// Runs under Node.js 22+ with a faithful mock of EdgeOne KV global binding.

import assert from "node:assert/strict";
import path from "node:path";
import { pathToFileURL } from "node:url";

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
const envOk = { ADMIN_TOKEN: TOKEN };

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
});

// Bind mock Blob store first (primary EdgeOne Makers storage path!)
const kv = createMockKV();
globalThis.__KR_TEST_BLOB_STORE = kv;

// 2. Active Blob store + configured token health check
await test("health reports ok=true and storage='blob' when Blob store & ADMIN_TOKEN ready", async () => {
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
  assert.equal(body.count, 0);
});

// 3. Fail-closed auth when ADMIN_TOKEN is missing or too short
await test("GET /reports fails closed (503) when ADMIN_TOKEN unset", async () => {
  const res = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports"),
    env: {},
  });
  assert.equal(res.status, 503);
});

await test("GET /reports rejects wrong or missing Bearer token (401)", async () => {
  const r1 = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports"),
    env: envOk,
  });
  assert.equal(r1.status, 401);

  const r2 = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports", {
      headers: { Authorization: "Bearer wrong_token_here" },
    }),
    env: envOk,
  });
  assert.equal(r2.status, 401);
});

// 4. Reject invalid payloads on POST /report
await test("POST /report rejects wrong method, invalid JSON, wrong format, and >512KB payload", async () => {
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

  const rHuge = await reportMod.onRequest({
    request: new Request("https://test.edgeone.app/report", {
      method: "POST",
      body: JSON.stringify({
        format: "kr-mp-report-v1",
        pad: "A".repeat(520 * 1024),
      }),
    }),
    env: envOk,
  });
  assert.equal(rHuge.status, 413);
});

// 5. Upload valid envelope report & fetch via list + path param + query fallback
let uploadedCode = "";
await test("POST /report accepts { note, report } envelope and returns #R-XXXX code", async () => {
  const sampleReport = {
    format: "kr-mp-report-v1",
    reason: "desync",
    env: { mod_version: "2.5.11", os: "Windows" },
    match: { level_idx: 101, level_name: "1代 第1关", desync: { tick: 960 } },
    _summary: { fingerprint: "DESYNC:101:enemy", desync_first_sub: "enemy" },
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
  assert.match(body.code, /^R-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{4}$/);
  assert.ok(body.bytes > 100);
  uploadedCode = body.code;

  // Verify raw IP was NEVER stored as a KV key
  for (const k of kv._map.keys()) {
    assert.ok(!k.includes("203.0.113.42"), "raw player IP must not be stored in KV keys");
  }
});

await test("GET /reports lists uploaded ticket with Diagnostics 2.0 metadata", async () => {
  const res = await reportsListMod.onRequest({
    request: new Request("https://test.edgeone.app/reports?limit=10", {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    env: envOk,
  });
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.count, 1);
  assert.equal(body.reports.length, 1);
  assert.equal(body.reports[0].code, uploadedCode);
  assert.equal(body.reports[0].desync_tick, 960);
  assert.equal(body.reports[0].fingerprint, "DESYNC:101:enemy");
  assert.equal(body.reports[0].desync_first_sub, "enemy");
  assert.equal(body.reports[0].note, "测试樱花不同步 第二行");
});

await test("GET /reports/:code returns full kr-mp-report-v1 JSON with ticket block", async () => {
  const shortCode = uploadedCode.slice(2).toLowerCase();
  const res = await reportByCodeMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports/${shortCode}`, {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    params: { code: shortCode },
    env: envOk,
  });
  assert.equal(res.status, 200);
  const doc = await res.json();
  assert.equal(doc.format, "kr-mp-report-v1");
  assert.equal(doc.ticket.code, uploadedCode);
  assert.equal(doc.ticket.note, "测试樱花不同步 第二行");
});

await test("GET /reports?code=... query fallback also returns full report", async () => {
  const res = await reportsListMod.onRequest({
    request: new Request(`https://test.edgeone.app/reports?code=${uploadedCode}&token=${TOKEN}`),
    env: envOk,
  });
  assert.equal(res.status, 200);
  const doc = await res.json();
  assert.equal(doc.ticket.code, uploadedCode);
});

// 6. Rate limiting (8/hour per IP -> 9th returns 429)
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

// 7. DELETE /reports/:code cleans KV and index
await test("DELETE /reports/:code removes report from KV and index", async () => {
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
});

// 8. KV fallback when Blob environment is unavailable (both globalThis and context.env)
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
});

console.log(`ALL ${passed}/${passed} EDGEONE CLOUD REPORT TESTS PASSED!`);
