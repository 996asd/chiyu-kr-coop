// KR-MP Cloud Report API (EdgeOne Pages Edge Function): GET /reports
// Maintainer-only endpoint (fail-closed if ADMIN_TOKEN is unset or <16 chars).
// Security: Authorization: Bearer ONLY (URL ?token= rejected 401), no wildcard CORS, full security headers.
// Indexing: Reads lock-free reverse-timestamp prefix keys idx/<revTs>_<code>.json with legacy index/list.json merge.
import { getStore } from "@edgeone/pages-blob";

const MIN_ADMIN_TOKEN_LEN = 16;

function normalizeListKeys(res, limit) {
  let keys = [];
  if (Array.isArray(res && res.blobs)) {
    keys = res.blobs.map((b) => (b && b.key) || "").filter(Boolean);
  } else if (Array.isArray(res && res.keys)) {
    keys = res.keys.map((x) => (typeof x === "string" ? x : (x && (x.key || x.name)) || "")).filter(Boolean);
  }
  keys.sort();
  if (typeof limit === "number" && limit > 0 && keys.length > limit) {
    keys = keys.slice(0, limit);
  }
  return keys;
}

function openStorage(env) {
  if (typeof globalThis !== "undefined" && globalThis.__KR_TEST_BLOB_STORE) {
    const mock = globalThis.__KR_TEST_BLOB_STORE;
    return {
      kind: "blob",
      store: {
        get: (k) => mock.get(k),
        list: async ({ prefix = "", limit } = {}) => {
          if (typeof mock.list !== "function") return [];
          const res = await mock.list({ prefix, limit, paginate: true });
          return normalizeListKeys(res, limit);
        },
      },
    };
  }
  try {
    const bs = getStore({ name: "kr-mp-reports", consistency: "strong" });
    return {
      kind: "blob",
      store: {
        get: (k) => bs.get(k, { type: "text", consistency: "strong" }),
        list: async ({ prefix = "", limit, paginate = true } = {}) => {
          const opts = { prefix, paginate, consistency: "strong" };
          if (typeof limit === "number" && limit > 0) opts.limit = limit;
          const res = await bs.list(opts);
          return normalizeListKeys(res, limit);
        },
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
          list: async ({ prefix = "", limit } = {}) => {
            if (typeof kv.list !== "function") return [];
            const res = await kv.list({ prefix });
            return normalizeListKeys(res, limit);
          },
        },
      };
    }
    return { kind: "none", store: null };
  }
}

function buildAdminHeaders(request, env, extra = {}) {
  const headers = {
    "X-Content-Type-Options": "nosniff",
    "Cache-Control": "no-store",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
    ...extra,
  };
  const allowed = env && typeof env.ALLOWED_ORIGIN === "string" ? env.ALLOWED_ORIGIN.trim() : "";
  const origin = request && request.headers ? (request.headers.get("origin") || "").trim() : "";
  if (allowed && origin && origin === allowed) {
    headers["Access-Control-Allow-Origin"] = allowed;
    headers["Access-Control-Allow-Methods"] = "GET, OPTIONS";
    headers["Access-Control-Allow-Headers"] = "Authorization";
    headers["Vary"] = "Origin";
  }
  return headers;
}

function jsonResp(request, env, obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: buildAdminHeaders(request, env, {
      "Content-Type": "application/json; charset=UTF-8",
    }),
  });
}

async function timingSafeEqualStr(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const enc = new TextEncoder();
  const [da, db] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(a)),
    crypto.subtle.digest("SHA-256", enc.encode(b)),
  ]);
  const ba = new Uint8Array(da);
  const bb = new Uint8Array(db);
  let diff = 0;
  for (let i = 0; i < ba.length; i++) {
    diff |= ba[i] ^ bb[i];
  }
  return diff === 0;
}

async function checkAuth(request, env, url) {
  const expected = env && typeof env.ADMIN_TOKEN === "string" ? env.ADMIN_TOKEN.trim() : "";
  if (expected.length < MIN_ADMIN_TOKEN_LEN) {
    return {
      ok: false,
      status: 503,
      error: "ADMIN_TOKEN 未配置（至少 16 位），已按安全策略禁止读取",
    };
  }
  if (url.searchParams.has("token")) {
    return {
      ok: false,
      status: 401,
      error: "禁止在 URL 中使用 ?token= 传递密钥，请改用 Authorization: Bearer <ADMIN_TOKEN> 请求头",
    };
  }
  let got = "";
  const auth = request.headers.get("authorization") || "";
  if (auth.toLowerCase().startsWith("bearer ")) {
    got = auth.slice(7).trim();
  }
  if (!got || !(await timingSafeEqualStr(got, expected))) {
    return { ok: false, status: 401, error: "Unauthorized (Authorization: Bearer header required)" };
  }
  return { ok: true };
}

function normalizeCode(raw) {
  let c = String(raw || "").trim().replace(/^#+/, "").toUpperCase();
  if (/^[A-Z0-9]{4}$/.test(c)) c = "R-" + c;
  if (!/^R-[A-Z0-9]{4,6}$/.test(c)) return null;
  return c;
}

export async function onRequest({ request, env }) {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: buildAdminHeaders(request, env),
    });
  }
  if (request.method !== "GET") {
    return jsonResp(request, env, { ok: false, error: "Method Not Allowed" }, 405);
  }

  const url = new URL(request.url);
  const auth = await checkAuth(request, env, url);
  if (!auth.ok) {
    return jsonResp(request, env, { ok: false, error: auth.error }, auth.status);
  }

  const st = openStorage(env);
  if (!st.store) {
    return jsonResp(request, env, { ok: false, error: "云端存储未就绪" }, 503);
  }

  // Optional single-ticket query fallback: GET /reports?code=R-4K9A (Bearer header required!)
  const qCode = url.searchParams.get("code");
  if (qCode) {
    const norm = normalizeCode(qCode);
    if (!norm) return jsonResp(request, env, { ok: false, error: "无效的反馈码格式" }, 400);
    const rawDoc = await st.store.get("reports/" + norm + ".json");
    if (!rawDoc) return jsonResp(request, env, { ok: false, error: "未找到反馈码 #" + norm }, 404);
    return new Response(rawDoc, {
      status: 200,
      headers: buildAdminHeaders(request, env, {
        "Content-Type": "application/json; charset=UTF-8",
      }),
    });
  }

  let limit = parseInt(url.searchParams.get("limit") || "20", 10);
  if (!Number.isFinite(limit) || limit <= 0) limit = 20;
  if (limit > 200) limit = 200;

  // Primary path: Lock-free reverse-timestamp prefix listing (idx/<revTs>_<code>.json)
  let prefixKeys = [];
  try {
    if (typeof st.store.list === "function") {
      prefixKeys = await st.store.list({ prefix: "idx/", paginate: true });
    }
  } catch (_e) {
    prefixKeys = [];
  }

  const seenCodes = new Set();
  const reports = [];
  const fetchKeys = prefixKeys.slice(0, limit);
  if (fetchKeys.length > 0) {
    const rawItems = await Promise.all(
      fetchKeys.map((k) => st.store.get(k).catch(() => null))
    );
    for (const raw of rawItems) {
      if (!raw) continue;
      try {
        const obj = JSON.parse(raw);
        if (obj && obj.code && !seenCodes.has(obj.code)) {
          seenCodes.add(obj.code);
          reports.push(obj);
        }
      } catch (_e) {}
    }
  }

  // Legacy fallback / migration merge: read historical index/list.json if present
  let legacyCount = 0;
  try {
    const rawLegacy = await st.store.get("index/list.json");
    if (rawLegacy) {
      const parsed = JSON.parse(rawLegacy);
      if (Array.isArray(parsed)) {
        for (const item of parsed) {
          if (!item || !item.code || seenCodes.has(item.code)) continue;
          legacyCount += 1;
          if (reports.length < limit) {
            seenCodes.add(item.code);
            reports.push(item);
          }
        }
      }
    }
  } catch (_e) {}

  return jsonResp(request, env, {
    count: prefixKeys.length + legacyCount,
    storage: st.kind,
    index_mode: "prefix",
    reports: reports.slice(0, limit),
  });
}
