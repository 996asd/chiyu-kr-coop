// KR-MP Cloud Report API (EdgeOne Pages Edge Function): GET /reports
// Maintainer-only endpoint (fail-closed if ADMIN_TOKEN is unset or <16 chars).
// Security: Authorization: Bearer ONLY (URL ?token= rejected 401), no wildcard CORS, full security headers.
// Indexing: Reads lock-free reverse-timestamp prefix keys idx/<revTs>_<code>.json with legacy index/list.json merge.
import { getStore } from "@edgeone/pages-blob";

const MIN_ADMIN_TOKEN_LEN = 16;
const HYDRATE_BATCH_SIZE = 8;
const HYDRATE_MAX_ITEMS = 100;

function normalizeArch(raw) {
  if (typeof raw !== "string") return "";
  const low = raw.trim().toLowerCase();
  if (!low || low === "unknown" || low === "?") return "";
  if (low === "x86_64" || low === "x64" || low === "amd64" || low === "win64") return "x86_64";
  if (low === "arm64" || low === "aarch64" || low === "arm64-v8a") return "arm64";
  if (low === "x86" || low === "i386" || low === "i686" || low === "win32") return "x86";
  if (low === "arm" || low === "armeabi-v7a" || low === "armv7") return "arm";
  return low.slice(0, 24);
}

function inferArch(envObj, osName) {
  const explicit = normalizeArch(envObj && envObj.arch);
  if (explicit) return explicit;
  if (envObj && envObj.is_android) return "arm64";
  const low = String(osName || "").trim().toLowerCase();
  if (low === "android" || low === "ios") return "arm64";
  if (low === "windows") return "x86_64";
  return "";
}

function hasNonUhModification(integ) {
  if (!integ || typeof integ !== "object" || integ.status !== "modified") return false;
  const mods = Array.isArray(integ.modified) ? integ.modified : [];
  const miss = Array.isArray(integ.missing) ? integ.missing : [];
  if (miss.length > 0) return true;
  if (mods.length === 0) return true;
  for (const item of mods) {
    const clean = String(item || "").replace(/\([^)]*\)$/, "").replace(/\\/g, "/").trim().toLowerCase();
    if (clean && clean !== "uh.lua" && !clean.endsWith("/uh.lua")) return true;
  }
  return false;
}

function extractCrashLocFallback(tb) {
  if (typeof tb !== "string" || !tb) return "";
  const lines = tb.split(/\r?\n/);
  const headMatch = (lines[0] || "").match(/([\w.-]+\.lua):(\d+)/);
  const isWrapFile = (f) => {
    const low = String(f || "").toLowerCase();
    return low === "boot.lua" || low === "hooks.lua";
  };
  let firstApp = "";
  let firstAny = "";
  for (let i = 1; i < lines.length; i++) {
    const ln = lines[i];
    if (/^\s*\[C\]:/.test(ln) || /in function '(?:xpcall|pcall|error|assert)'/i.test(ln)) continue;
    const m = ln.match(/([\w.-]+\.lua):(\d+)/);
    if (m) {
      const loc = `${m[1]}:${m[2]}`;
      if (!firstAny) firstAny = loc;
      if (!isWrapFile(m[1]) && !firstApp) firstApp = loc;
    }
  }
  if (headMatch && !isWrapFile(headMatch[1])) return `${headMatch[1]}:${headMatch[2]}`;
  if (firstApp) return firstApp;
  if (firstAny) return firstAny;
  if (headMatch) return `${headMatch[1]}:${headMatch[2]}`;
  return "";
}

function needsHydration(obj) {
  if (!obj || !obj.code) return false;
  if (typeof obj.env_noise !== "boolean") return true;
  if (typeof obj.mode !== "string") return true;
  if (typeof obj.crash_loc !== "string") return true;
  if (typeof obj.match_seed !== "number" && typeof obj.seed !== "number") return true;
  if (typeof obj.ver !== "string" || typeof obj.arch !== "string") return true;
  return false;
}

function normalizeReportListItem(idxObj, fullDoc) {
  const idx = idxObj && typeof idxObj === "object" ? idxObj : {};
  const doc = fullDoc && typeof fullDoc === "object" ? fullDoc : null;
  const sum = doc && doc._summary && typeof doc._summary === "object" ? doc._summary : null;
  const env = doc && doc.env && typeof doc.env === "object" ? doc.env : null;
  const net = doc && doc.network && typeof doc.network === "object" ? doc.network : null;
  const match = doc && doc.match && typeof doc.match === "object" ? doc.match : null;
  const ticket = doc && doc.ticket && typeof doc.ticket === "object" ? doc.ticket : null;
  const crashTb = doc && doc.crash && typeof doc.crash.traceback === "string" ? doc.crash.traceback : "";

  const code = String(idx.code || (ticket && ticket.code) || "");
  const ver = String(idx.ver || idx.mod_ver || (env && env.mod_version) || (sum && sum.ver) || "");
  const osName = String(idx.os || (env && env.os) || (sum && sum.os) || "");
  const arch = String(
    normalizeArch(idx.arch) ||
    normalizeArch(sum && sum.arch) ||
    inferArch(env, osName) ||
    ""
  );
  const peerVer = String(idx.peer_ver || (sum && sum.peer_ver) || (net && net.peer_mod_ver) || "");
  const peerOs = String(idx.peer_os || (sum && sum.peer_os) || (net && net.peer_os) || "");
  const peerArch = String(
    normalizeArch(idx.peer_arch) ||
    normalizeArch(sum && sum.peer_arch) ||
    inferArch(null, peerOs) ||
    ""
  );
  const matchSeed = Number(
    idx.match_seed ?? idx.seed ?? (match && match.seed) ?? (doc && doc.blackbox && doc.blackbox.cfg && doc.blackbox.cfg.seed) ?? 0
  ) || 0;
  const levelIdx = Number(idx.level_idx ?? (match && match.level_idx) ?? (sum && sum.level_idx) ?? 0) || 0;
  const levelName = String(idx.level_name || (match && match.level_name) || (sum && sum.level) || "");
  const pid = Number(idx.pid ?? (match && match.pid) ?? 0) || 0;
  const mode = String(idx.mode || (net && net.mode) || (match && match.net_mode) || "");
  const desyncTick = Number(
    idx.desync_tick ?? (match && match.desync && match.desync.tick) ?? 0
  ) || 0;
  const desyncFirstSub = String(idx.desync_first_sub || (sum && sum.desync_first_sub) || "");
  const hasCrash = Boolean(idx.has_crash || crashTb.length > 0);
  const crashLoc = String(
    idx.crash_loc ||
    (sum && sum.crash_loc) ||
    (crashTb ? extractCrashLocFallback(crashTb) : "") ||
    ""
  );
  const fingerprint = String(idx.fingerprint || (sum && sum.fingerprint) || "");
  const fpHash = String(idx.fp_hash || (sum && sum.fp_hash) || "");
  const severity = String(
    idx.severity ||
    (sum && sum.severity) ||
    (hasCrash || desyncTick > 0 ? "critical" : "info")
  );
  const tags = Array.isArray(sum && sum.tags) ? sum.tags : [];
  let envNoise = false;
  if (typeof idx.env_noise === "boolean") {
    envNoise = idx.env_noise;
  } else if (sum && typeof sum.env_noise === "boolean") {
    envNoise = sum.env_noise;
  } else if (fingerprint.startsWith("ENV_NOISE:")) {
    envNoise = true;
  } else if (tags.includes("ENV_NOISE") || tags.includes("PEER_VERSION_MISMATCH")) {
    envNoise = true;
  } else if (ver && peerVer && ver !== peerVer) {
    envNoise = true;
  } else if (doc && hasNonUhModification(doc.integrity)) {
    envNoise = true;
  }
  const envNoiseReason = String(
    idx.env_noise_reason ||
    (sum && sum.env_noise_reason) ||
    (envNoise && ver && peerVer && ver !== peerVer ? "peer_version_mismatch" : "") ||
    (envNoise && doc && hasNonUhModification(doc.integrity) ? "modified_client_files" : "") ||
    ""
  );
  const note = String(
    idx.note ||
    (ticket && ticket.note) ||
    (doc && doc.note) ||
    (doc && doc.user_note) ||
    ""
  );
  const receivedAt = String(
    idx.received_at ||
    (ticket && ticket.received_at) ||
    (doc && doc.created_at) ||
    ""
  );

  return {
    code,
    filename: String(idx.filename || (code ? code + ".json" : "")),
    received_at: receivedAt,
    bytes: Number(idx.bytes) || 0,
    ver,
    mod_ver: ver,
    os: osName,
    arch,
    peer_ver: peerVer,
    peer_os: peerOs,
    peer_arch: peerArch,
    reason: String(idx.reason || (doc && doc.reason) || ""),
    mode,
    level_idx: levelIdx,
    level_name: levelName,
    match_seed: matchSeed,
    seed: matchSeed,
    pid,
    desync_tick: desyncTick,
    desync_first_sub: desyncFirstSub,
    has_crash: hasCrash,
    crash_loc: crashLoc,
    env_noise: envNoise,
    env_noise_reason: envNoiseReason,
    fingerprint,
    fp_hash: fpHash,
    severity,
    note,
    has_blackbox: Boolean(idx.has_blackbox || (doc && doc.blackbox && doc.blackbox.cfg)),
    compressed: Boolean(idx.compressed),
  };
}

async function hydrateReportItems(store, rawList) {
  const out = new Array(rawList.length);
  let hydrated = 0;
  for (let i = 0; i < rawList.length; i += HYDRATE_BATCH_SIZE) {
    const batch = rawList.slice(i, i + HYDRATE_BATCH_SIZE);
    const resolved = await Promise.all(
      batch.map(async (item) => {
        if (!needsHydration(item) || hydrated >= HYDRATE_MAX_ITEMS) {
          return normalizeReportListItem(item, null);
        }
        const safeCode = normalizeCode(item.code);
        if (!safeCode) {
          return normalizeReportListItem(item, null);
        }
        hydrated += 1;
        let fullDoc = null;
        try {
          const rawDoc = await store.get("reports/" + safeCode + ".json");
          if (rawDoc) {
            fullDoc = JSON.parse(rawDoc);
          }
        } catch (_e) {
          fullDoc = null;
        }
        return normalizeReportListItem(item, fullDoc);
      })
    );
    for (let j = 0; j < resolved.length; j++) {
      out[i + j] = resolved[j];
    }
  }
  return out;
}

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

  const normalized = await hydrateReportItems(st.store, reports.slice(0, limit));

  return jsonResp(request, env, {
    count: prefixKeys.length + legacyCount,
    storage: st.kind,
    index_mode: "prefix",
    reports: normalized,
  });
}
