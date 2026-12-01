// KR-MP Cloud Report API (EdgeOne Pages Edge Function): GET / DELETE /reports/:code
// Maintainer-only endpoint (fail-closed if ADMIN_TOKEN is unset).
// Uses EdgeOne Pages Blob Storage (strong consistency) with KV fallback.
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
      "Access-Control-Allow-Methods": "GET, DELETE, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization",
    },
  });
}

function timingSafeEqualStr(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const enc = new TextEncoder();
  const ba = enc.encode(a);
  const bb = enc.encode(b);
  if (ba.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ba.length; i++) {
    diff |= ba[i] ^ bb[i];
  }
  return diff === 0;
}

function checkAuth(request, env, url) {
  const expected = env && typeof env.ADMIN_TOKEN === "string" ? env.ADMIN_TOKEN.trim() : "";
  if (expected.length < 8) {
    return { ok: false, status: 503, error: "ADMIN_TOKEN 未配置（至少 8 位），已按安全策略禁止读取" };
  }
  let got = "";
  const auth = request.headers.get("authorization") || "";
  if (auth.toLowerCase().startsWith("bearer ")) {
    got = auth.slice(7).trim();
  }
  if (!got) {
    got = (url.searchParams.get("token") || "").trim();
  }
  if (!got || !timingSafeEqualStr(got, expected)) {
    return { ok: false, status: 401, error: "Unauthorized" };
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
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, DELETE, OPTIONS",
        "Access-Control-Allow-Headers": "Content-Type, Authorization",
      },
    });
  }
  if (request.method !== "GET" && request.method !== "DELETE") {
    return jsonResp({ ok: false, error: "Method Not Allowed" }, 405);
  }

  const url = new URL(request.url);
  const auth = checkAuth(request, env, url);
  if (!auth.ok) {
    return jsonResp({ ok: false, error: auth.error }, auth.status);
  }

  const st = openStorage(env);
  if (!st.store) {
    return jsonResp({ ok: false, error: "云端存储未就绪" }, 503);
  }

  const rawParam = (params && params.code) || url.pathname.split("/").pop() || "";
  const norm = normalizeCode(decodeURIComponent(rawParam));
  if (!norm) {
    return jsonResp({ ok: false, error: "无效的反馈码格式" }, 400);
  }

  if (request.method === "DELETE") {
    if (typeof st.store.delete === "function") {
      try { await st.store.delete("reports/" + norm + ".json"); } catch (_e) {}
    }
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
    return jsonResp({ ok: true, deleted: norm });
  }

  const rawDoc = await st.store.get("reports/" + norm + ".json");
  if (!rawDoc) {
    return jsonResp({ ok: false, error: "未找到反馈码 #" + norm }, 404);
  }

  return new Response(rawDoc, {
    status: 200,
    headers: {
      "Content-Type": "application/json; charset=UTF-8",
      "Cache-Control": "no-store",
      "Access-Control-Allow-Origin": "*",
    },
  });
}
