// KR-MP Cloud Report API (EdgeOne Pages Edge Function): GET /health
// Public readiness & storage check (never leaks secrets or player data).
import { getStore } from "@edgeone/pages-blob";

const MIN_ADMIN_TOKEN_LEN = 16;

function normalizeListKeys(res) {
  let keys = [];
  if (Array.isArray(res && res.blobs)) {
    keys = res.blobs.map((b) => (b && b.key) || "").filter(Boolean);
  } else if (Array.isArray(res && res.keys)) {
    keys = res.keys.map((x) => (typeof x === "string" ? x : (x && (x.key || x.name)) || "")).filter(Boolean);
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
        list: typeof mock.list === "function"
          ? async ({ prefix = "", limit } = {}) => normalizeListKeys(await mock.list({ prefix, limit, paginate: true }))
          : null,
      },
    };
  }
  try {
    const bs = getStore({ name: "kr-mp-reports", consistency: "strong" });
    return {
      kind: "blob",
      store: {
        get: (k) => bs.get(k, { type: "text", consistency: "strong" }),
        list: async ({ prefix = "", limit } = {}) => {
          const opts = { prefix, paginate: true, consistency: "strong" };
          if (typeof limit === "number" && limit > 0) opts.limit = limit;
          return normalizeListKeys(await bs.list(opts));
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
          list: typeof kv.list === "function"
            ? async ({ prefix = "" } = {}) => normalizeListKeys(await kv.list({ prefix }))
            : null,
        },
      };
    }
    return { kind: "none", store: null, err: String((_blobErr && _blobErr.code) || "no_storage") };
  }
}

function securityHeaders(extra = {}) {
  return {
    "X-Content-Type-Options": "nosniff",
    "Cache-Control": "no-store",
    "Referrer-Policy": "no-referrer",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
    ...extra,
  };
}

function jsonResp(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: securityHeaders({
      "Content-Type": "application/json; charset=UTF-8",
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET, OPTIONS",
    }),
  });
}

export async function onRequest({ request, env }) {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: securityHeaders({
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, OPTIONS",
      }),
    });
  }
  if (request.method !== "GET" && request.method !== "HEAD") {
    return jsonResp({ ok: false, error: "Method Not Allowed" }, 405);
  }

  const st = openStorage(env);
  const authConfigured = Boolean(
    env && typeof env.ADMIN_TOKEN === "string" && env.ADMIN_TOKEN.trim().length >= MIN_ADMIN_TOKEN_LEN
  );
  let count = 0;
  let storageOk = false;
  let errCode = st.err || null;

  if (st.store) {
    try {
      if (typeof st.store.list === "function") {
        const keys = await st.store.list({ prefix: "idx/", limit: 200 });
        storageOk = true;
        count = keys.length;
        if (count === 0) {
          // Legacy pre-prefix migration fallback count
          const rawIdx = await st.store.get("index/list.json");
          if (rawIdx) {
            const parsed = JSON.parse(rawIdx);
            if (Array.isArray(parsed)) count = parsed.length;
          }
        }
      } else {
        const rawIdx = await st.store.get("index/list.json");
        storageOk = true;
        if (rawIdx) {
          const parsed = JSON.parse(rawIdx);
          if (Array.isArray(parsed)) count = parsed.length;
        }
      }
    } catch (e) {
      storageOk = false;
      errCode = String((e && (e.code || e.message)) || "storage_read_failed").slice(0, 120);
    }
  }

  return jsonResp({
    ok: storageOk,
    service: "kr-mp-edgeone-report",
    report_ok: storageOk,
    storage: st.kind,
    storage_ok: storageOk,
    auth_configured: authConfigured,
    index_mode: "prefix",
    gzip_ok: typeof DecompressionStream !== "undefined",
    count,
    ...(errCode && !storageOk ? { storage_err: errCode } : {}),
  });
}
