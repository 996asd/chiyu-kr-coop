// KR-MP Cloud Report API (EdgeOne Pages Edge Function): GET / DELETE /reports/:code
// Maintainer-only endpoint (fail-closed if ADMIN_TOKEN is unset or <16 chars).
// Security: Authorization: Bearer ONLY (URL ?token= rejected 401), no wildcard CORS, full security headers.
import { getStore } from "@edgeone/pages-blob";

const MIN_ADMIN_TOKEN_LEN = 16;

function normalizeListKeys(res) {
  let keys = [];
  if (Array.isArray(res && res.blobs)) {
    keys = res.blobs.map((b) => (b && b.key) || "").filter(Boolean);
  } else if (Array.isArray(res && res.keys)) {
    keys = res.keys.map((x) => (typeof x === "string" ? x : (x && (x.key || x.name)) || "")).filter(Boolean);
  }
  keys.sort();
  return keys;
}

function openStorage(env) {
  if (typeof globalThis !== "undefined" && globalThis.__KR_TEST_BLOB_STORE) {
    const mock = globalThis.__KR_TEST_BLOB_STORE;
    return {
      kind: "blob",
      store: {
        get: (k) => mock.get(k),
        put: (k, v) => mock.put(k, v),
        delete: (k) => (typeof mock.delete === "function" ? mock.delete(k) : Promise.resolve()),
        list: async ({ prefix = "" } = {}) => {
          if (typeof mock.list !== "function") return [];
          const res = await mock.list({ prefix, paginate: true });
          return normalizeListKeys(res);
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
        put: (k, v) => bs.set(k, v),
        delete: (k) => bs.delete(k),
        list: async ({ prefix = "" } = {}) => {
          const res = await bs.list({ prefix, paginate: true, consistency: "strong" });
          return normalizeListKeys(res);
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
          put: (k, v) => kv.put(k, v),
          delete: (k) => (typeof kv.delete === "function" ? kv.delete(k) : Promise.resolve()),
          list: async ({ prefix = "" } = {}) => {
            if (typeof kv.list !== "function") return [];
            const res = await kv.list({ prefix });
            return normalizeListKeys(res);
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
    headers["Access-Control-Allow-Methods"] = "GET, DELETE, OPTIONS";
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

export async function onRequest({ request, params, env }) {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: buildAdminHeaders(request, env),
    });
  }
  if (request.method !== "GET" && request.method !== "DELETE") {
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

  const rawParam = (params && params.code) || url.pathname.split("/").pop() || "";
  let decodedParam = "";
  try {
    decodedParam = decodeURIComponent(rawParam);
  } catch (_e) {
    return jsonResp(request, env, { ok: false, error: "无效的反馈码格式" }, 400);
  }
  const norm = normalizeCode(decodedParam);
  if (!norm) {
    return jsonResp(request, env, { ok: false, error: "无效的反馈码格式" }, 400);
  }

  if (request.method === "DELETE") {
    if (typeof st.store.delete === "function") {
      try { await st.store.delete("reports/" + norm + ".json"); } catch (_e) {}
    }
    // Delete corresponding lock-free prefix index entry idx/<revTs>_<code>.json
    try {
      if (typeof st.store.list === "function") {
        const idxKeys = await st.store.list({ prefix: "idx/" });
        const suffix = "_" + norm + ".json";
        for (const k of idxKeys) {
          if (k.endsWith(suffix)) {
            await st.store.delete(k);
          }
        }
      }
    } catch (_e) {}
    // Also clean legacy index/list.json ONLY if it already exists
    try {
      const rawIdx = await st.store.get("index/list.json");
      if (rawIdx) {
        const parsed = JSON.parse(rawIdx);
        if (Array.isArray(parsed)) {
          const next = parsed.filter((item) => item && item.code !== norm);
          await st.store.put("index/list.json", JSON.stringify(next));
        }
      }
    } catch (_e) {}
    return jsonResp(request, env, { ok: true, deleted: norm });
  }

  const rawDoc = await st.store.get("reports/" + norm + ".json");
  if (!rawDoc) {
    return jsonResp(request, env, { ok: false, error: "未找到反馈码 #" + norm }, 404);
  }

  return new Response(rawDoc, {
    status: 200,
    headers: buildAdminHeaders(request, env, {
      "Content-Type": "application/json; charset=UTF-8",
    }),
  });
}
