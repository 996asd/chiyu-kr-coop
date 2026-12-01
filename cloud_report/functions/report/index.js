// KR-MP Cloud Report API (EdgeOne Pages Edge Function): POST /report
// Uses EdgeOne Pages Blob Storage (strong consistency, auto-provisioned) with KV fallback.
// Enforces 512 KB cap, format check, hashed-IP rate limiting (8/hour), and 200-report rolling retention.
import { getStore } from "@edgeone/pages-blob";

const MAX_BYTES = 512 * 1024;
const MAX_REPORTS = 200;
const MAX_PER_HOUR = 8;
const RATE_TTL_SEC = 3600;
const CODE_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"; // 32 unambiguous chars (matches Go server)

function openStorage(env) {
  if (typeof globalThis !== "undefined" && globalThis.__KR_TEST_BLOB_STORE) {
    return { kind: "blob", store: globalThis.__KR_TEST_BLOB_STORE };
  }
  try {
    const bs = getStore({ name: "kr-mp-reports", consistency: "strong" });
    return {
      kind: "blob",
      store: {
        get: (k) => bs.get(k, { type: "text", consistency: "strong" }),
        put: (k, v) => bs.set(k, v),
        delete: (k) => bs.delete(k),
      },
    };
  } catch (_blobErr) {
    const kv =
      (typeof KR_REPORTS_KV !== "undefined" && KR_REPORTS_KV) ||
      (typeof globalThis !== "undefined" && globalThis.KR_REPORTS_KV) ||
      (env && env.KR_REPORTS_KV) ||
      null;
    if (kv) {
      return {
        kind: "kv",
        store: {
          get: (k) => kv.get(k),
          put: async (k, v, ttlSec) => {
            if (ttlSec && ttlSec >= 60) {
              try { await kv.put(k, v, { expirationTtl: ttlSec }); return; } catch (_e) {}
            }
            await kv.put(k, v);
          },
          delete: (k) => (typeof kv.delete === "function" ? kv.delete(k) : Promise.resolve()),
        },
      };
    }
    return { kind: "none", store: null };
  }
}

function jsonResp(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: {
      "Content-Type": "application/json; charset=UTF-8",
      "Cache-Control": "no-store",
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization",
    },
  });
}

async function safeDelete(store, key) {
  if (store && typeof store.delete === "function") {
    try { await store.delete(key); } catch (_e) {}
  }
}

function formatBeijingTime(d) {
  const bj = new Date(d.getTime() + 8 * 3600 * 1000);
  const pad = (n) => String(n).padStart(2, "0");
  return (
    bj.getUTCFullYear() + "-" +
    pad(bj.getUTCMonth() + 1) + "-" +
    pad(bj.getUTCDate()) + " " +
    pad(bj.getUTCHours()) + ":" +
    pad(bj.getUTCMinutes()) + ":" +
    pad(bj.getUTCSeconds()) + " +08:00"
  );
}

function getClientIp(request) {
  const raw =
    request.headers.get("eo-connecting-ip") ||
    request.headers.get("x-forwarded-for") ||
    request.headers.get("cf-connecting-ip") ||
    request.headers.get("x-real-ip") ||
    "unknown";
  return String(raw).split(",")[0].trim() || "unknown";
}

async function sha256HexShort(text) {
  try {
    const data = new TextEncoder().encode(String(text));
    const digest = await crypto.subtle.digest("SHA-256", data);
    const bytes = new Uint8Array(digest);
    let hex = "";
    for (let i = 0; i < 8; i++) {
      hex += bytes[i].toString(16).padStart(2, "0");
    }
    return hex;
  } catch (_e) {
    let h = 2166136261;
    const s = String(text);
    for (let i = 0; i < s.length; i++) {
      h ^= s.charCodeAt(i);
      h = Math.imul(h, 16777619) >>> 0;
    }
    return h.toString(16).padStart(8, "0");
  }
}

function genTicketCode() {
  const buf = new Uint8Array(4);
  if (typeof crypto !== "undefined" && crypto.getRandomValues) {
    crypto.getRandomValues(buf);
  } else {
    for (let i = 0; i < 4; i++) buf[i] = Math.floor(Math.random() * 256);
  }
  let s = "R-";
  for (let i = 0; i < 4; i++) {
    s += CODE_ALPHABET[buf[i] & 31];
  }
  return s;
}

function cleanNote(raw) {
  if (typeof raw !== "string") return "";
  return raw.replace(/[\r\n\t]+/g, " ").trim().slice(0, 200);
}

export async function onRequest({ request, env }) {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "POST, OPTIONS",
        "Access-Control-Allow-Headers": "Content-Type, Authorization",
      },
    });
  }
  if (request.method !== "POST") {
    return jsonResp({ ok: false, error: "仅支持 POST 上传" }, 405);
  }

  const st = openStorage(env);
  if (!st.store) {
    return jsonResp({ ok: false, error: "云端存储暂未就绪（请稍后重试或用本地导出）" }, 503);
  }
  const store = st.store;

  const contentLen = Number(request.headers.get("content-length") || 0);
  if (contentLen > MAX_BYTES + 4096) {
    return jsonResp({ ok: false, error: "报错包超过 512 KB 上限" }, 413);
  }

  let rawText = "";
  try {
    rawText = await request.text();
  } catch (_e) {
    return jsonResp({ ok: false, error: "读取上传数据失败" }, 400);
  }

  const encoder = new TextEncoder();
  if (!rawText || encoder.encode(rawText).byteLength > MAX_BYTES + 4096) {
    return jsonResp({ ok: false, error: "报错包为空或超过 512 KB 上限" }, 413);
  }

  let payload;
  try {
    payload = JSON.parse(rawText);
  } catch (_e) {
    return jsonResp({ ok: false, error: "JSON 格式无效" }, 400);
  }
  if (!payload || typeof payload !== "object") {
    return jsonResp({ ok: false, error: "请求体必须是 JSON 对象" }, 400);
  }

  const isEnvelope = payload.report && typeof payload.report === "object";
  const report = isEnvelope ? payload.report : payload;
  const note = cleanNote(isEnvelope ? payload.note : (report.note || ""));

  if (report.format !== "kr-mp-report-v1") {
    return jsonResp({ ok: false, error: "仅接收 kr-mp-report-v1 格式的报错黑匣子" }, 400);
  }

  try {
    // Per-IP hourly rate limit (only stores SHA-256 prefix, never raw player IP)
    const ipHash = await sha256HexShort(getClientIp(request));
    const rateKey = "rate/" + ipHash + ".json";
    const nowMs = Date.now();
    const hourAgo = nowMs - RATE_TTL_SEC * 1000;
    let hits = [];
    try {
      const rawRate = await store.get(rateKey);
      if (rawRate) {
        const arr = JSON.parse(rawRate);
        if (Array.isArray(arr)) {
          hits = arr.filter((ts) => typeof ts === "number" && ts > hourAgo);
        }
      }
    } catch (_e) {
      hits = [];
    }
    if (hits.length >= MAX_PER_HOUR) {
      return jsonResp({ ok: false, error: "上传过于频繁，每小时最多上传 " + MAX_PER_HOUR + " 份报错" }, 429);
    }

    // Allocate collision-free ticket code (#R-XXXX)
    let code = "";
    for (let i = 0; i < 6; i++) {
      const cand = genTicketCode();
      const exists = await store.get("reports/" + cand + ".json");
      if (!exists) {
        code = cand;
        break;
      }
    }
    if (!code) {
      return jsonResp({ ok: false, error: "生成反馈码失败，请稍后重试" }, 500);
    }

    const receivedAt = formatBeijingTime(new Date(nowMs));
    report.ticket = {
      code,
      received_at: receivedAt,
      note,
    };

    const storedText = JSON.stringify(report);
    const storedBytes = encoder.encode(storedText).byteLength;
    if (storedBytes > MAX_BYTES) {
      return jsonResp({ ok: false, error: "报错包超过 512 KB 上限" }, 413);
    }

    await store.put("reports/" + code + ".json", storedText, 60 * 60 * 24 * 60);

    hits.push(nowMs);
    await store.put(rateKey, JSON.stringify(hits), RATE_TTL_SEC);

    const summary = {
      code,
      filename: code + ".json",
      received_at: receivedAt,
      bytes: storedBytes,
      mod_ver: String((report.env && report.env.mod_version) || ""),
      reason: String(report.reason || ""),
      level_idx: Number((report.match && report.match.level_idx) || 0) || 0,
      level_name: String((report.match && report.match.level_name) || ""),
      desync_tick: Number((report.match && report.match.desync && report.match.desync.tick) || 0) || 0,
      has_crash: Boolean(report.crash && typeof report.crash.traceback === "string" && report.crash.traceback.length > 0),
      note,
      os: String((report.env && report.env.os) || ""),
      fingerprint: String((report._summary && report._summary.fingerprint) || ""),
      desync_first_sub: String((report._summary && report._summary.desync_first_sub) || ""),
    };

    let idx = [];
    try {
      const rawIdx = await store.get("index/list.json");
      if (rawIdx) {
        const parsed = JSON.parse(rawIdx);
        if (Array.isArray(parsed)) idx = parsed;
      }
    } catch (_e) {
      idx = [];
    }

    idx.unshift(summary);
    while (idx.length > MAX_REPORTS) {
      const evicted = idx.pop();
      if (evicted && evicted.code) {
        await safeDelete(store, "reports/" + evicted.code + ".json");
      }
    }
    await store.put("index/list.json", JSON.stringify(idx));

    return jsonResp({
      ok: true,
      code,
      bytes: storedBytes,
      received_at: receivedAt,
      storage: st.kind,
    });
  } catch (err) {
    return jsonResp({
      ok: false,
      error: "云端写入失败：" + String((err && (err.code || err.message)) || "unknown").slice(0, 120),
    }, 502);
  }
}
