// KR-MP Cloud Report API (EdgeOne Pages Edge Function): GET /health
// Public readiness & storage check (never leaks secrets or player data).
import { getStore } from "@edgeone/pages-blob";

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
          put: (k, v) => kv.put(k, v),
          delete: (k) => (typeof kv.delete === "function" ? kv.delete(k) : Promise.resolve()),
        },
      };
    }
    return { kind: "none", store: null, err: String((_blobErr && _blobErr.code) || "no_storage") };
  }
}

function jsonResp(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: {
      "Content-Type": "application/json; charset=UTF-8",
      "Cache-Control": "no-store",
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization",
    },
  });
}

export async function onRequest({ request, env }) {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, OPTIONS",
        "Access-Control-Allow-Headers": "Content-Type, Authorization",
      },
    });
  }
  if (request.method !== "GET" && request.method !== "HEAD") {
    return jsonResp({ ok: false, error: "Method Not Allowed" }, 405);
  }

  const st = openStorage(env);
  const authConfigured = Boolean(env && typeof env.ADMIN_TOKEN === "string" && env.ADMIN_TOKEN.trim().length >= 8);
  let count = 0;
  let storageOk = false;
  let errCode = st.err || null;

  if (st.store) {
    try {
      const rawIdx = await st.store.get("index/list.json");
      storageOk = true;
      if (rawIdx) {
        const parsed = JSON.parse(rawIdx);
        if (Array.isArray(parsed)) count = parsed.length;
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
    count,
    ...(errCode && !storageOk ? { storage_err: errCode } : {}),
  });
}
