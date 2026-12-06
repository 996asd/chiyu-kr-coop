// KR-MP Cloud Report API (EdgeOne Pages Edge Function): POST /report
// Uses EdgeOne Pages Blob Storage (strong consistency, auto-provisioned) with KV fallback.
// Features:
//   - Native Gzip upload (Content-Encoding: gzip) via streaming DecompressionStream with 1.5 MB anti-Zip-Bomb cap
//   - 100% backward compatible with plain application/json uploads (512 KB cap)
//   - Lock-free reverse-timestamp prefix index (idx/<revTs>_<code>.json) eliminating index/list.json write races
//   - Salted IP-hash hourly bucket rate limiting (rl/<hourBucket>/<ipHash>, 8/hour) with low-frequency GC
//   - Rolling 200-report retention & full HTTP security headers
import { getStore } from "@edgeone/pages-blob";

const MAX_WIRE_BYTES = 512 * 1024;
const MAX_PLAIN_BYTES = 512 * 1024;
const MAX_GUNZIP_BYTES = 1536 * 1024; // 1.5 MB decompressed hard cap (anti-Zip-Bomb)
const MAX_REPORTS = 200;
const MAX_PER_HOUR = 8;
const RATE_TTL_SEC = 3600;
const REV_TS_MAX = 9999999999999;
const CODE_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"; // 32 unambiguous chars (matches Go server)

let postCounter = 0;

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
        put: (k, v, ttlSec) => (ttlSec ? mock.put(k, v, { expirationTtl: ttlSec }) : mock.put(k, v)),
        delete: (k) => (typeof mock.delete === "function" ? mock.delete(k) : Promise.resolve()),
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
        put: (k, v) => bs.set(k, v),
        delete: (k) => bs.delete(k),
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
          put: async (k, v, ttlSec) => {
            if (ttlSec && ttlSec >= 60) {
              try { await kv.put(k, v, { expirationTtl: ttlSec }); return; } catch (_e) {}
            }
            await kv.put(k, v);
          },
          delete: (k) => (typeof kv.delete === "function" ? kv.delete(k) : Promise.resolve()),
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
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Content-Encoding",
    }),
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
    request.headers.get("cf-connecting-ip") ||
    "unknown";
  return String(raw).split(",")[0].trim() || "unknown";
}

function getRateSalt(env) {
  if (env && typeof env.RATE_LIMIT_SALT === "string" && env.RATE_LIMIT_SALT.trim().length > 0) {
    return env.RATE_LIMIT_SALT.trim();
  }
  if (env && typeof env.RATE_SALT === "string" && env.RATE_SALT.trim().length > 0) {
    return env.RATE_SALT.trim();
  }
  if (env && typeof env.ADMIN_TOKEN === "string" && env.ADMIN_TOKEN.trim().length > 0) {
    return "krmp-rl:" + env.ADMIN_TOKEN.trim();
  }
  return "krmp-rl:default-v2";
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

function toUint8Array(value) {
  if (!value) return null;
  if (value instanceof Uint8Array) {
    return value.slice();
  }
  if (ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer, value.byteOffset, value.byteLength).slice();
  }
  if (value instanceof ArrayBuffer) {
    return new Uint8Array(value).slice();
  }
  if (typeof value === "string") {
    return new TextEncoder().encode(value);
  }
  return null;
}

function looksLikeJsonObjectBytes(bytes) {
  for (let i = 0; i < bytes.byteLength && i < 64; i++) {
    const b = bytes[i];
    if (b === 0x20 || b === 0x09 || b === 0x0a || b === 0x0d) continue;
    return b === 0x7b; // '{'
  }
  return false;
}

async function readBodyBytesLimited(request, maxBytes) {
  if (request.body && typeof request.body.getReader === "function") {
    const reader = request.body.getReader();
    const chunks = [];
    let total = 0;
    try {
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        const bytes = toUint8Array(value);
        if (bytes && bytes.byteLength) {
          total += bytes.byteLength;
          if (total > maxBytes) {
            try { await reader.cancel(); } catch (_e) {}
            const err = new Error("payload_too_large");
            err.status = 413;
            throw err;
          }
          chunks.push(bytes);
        }
      }
    } finally {
      try { reader.releaseLock(); } catch (_e) {}
    }
    const out = new Uint8Array(total);
    let off = 0;
    for (const c of chunks) {
      out.set(c, off);
      off += c.byteLength;
    }
    return out;
  }
  const ab = await request.arrayBuffer();
  if (ab.byteLength > maxBytes) {
    const err = new Error("payload_too_large");
    err.status = 413;
    throw err;
  }
  return new Uint8Array(ab);
}

async function gunzipLimited(compressedBytes, maxOutBytes) {
  if (typeof DecompressionStream === "undefined") {
    const err = new Error("gzip_not_supported");
    err.status = 415;
    throw err;
  }
  const ds = new DecompressionStream("gzip");
  const writer = ds.writable.getWriter();
  const reader = ds.readable.getReader();
  let writeErr = null;
  let abortedForLimit = false;
  const writePromise = (async () => {
    try {
      await writer.write(compressedBytes);
      await writer.close();
    } catch (e) {
      writeErr = e;
    }
  })();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      const bytes = toUint8Array(value);
      if (bytes && bytes.byteLength) {
        total += bytes.byteLength;
        if (total > maxOutBytes) {
          abortedForLimit = true;
          try { await reader.cancel(); } catch (_e) {}
          try { await writer.abort(); } catch (_e) {}
          const err = new Error("gunzip_exceeds_limit");
          err.status = 413;
          throw err;
        }
        chunks.push(bytes);
      }
    }
    await writePromise;
    if (writeErr && !abortedForLimit) {
      throw writeErr;
    }
  } finally {
    try { reader.releaseLock(); } catch (_e) {}
    try { writer.releaseLock(); } catch (_e) {}
  }
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.byteLength;
  }
  return out;
}

async function runMaintenanceCleanup(store, curHourBucket) {
  if (!store || typeof store.list !== "function") return;
  try {
    // 1. Evict tail reports beyond MAX_REPORTS (idx/ keys are lexicographically newest-first)
    const idxKeys = await store.list({ prefix: "idx/", paginate: true });
    if (idxKeys.length > MAX_REPORTS) {
      const stale = idxKeys.slice(MAX_REPORTS);
      for (const k of stale) {
        const m = k.match(/^idx\/\d+_(R-[A-Z0-9]{4,6})\.json$/);
        await safeDelete(store, k);
        if (m && m[1]) {
          await safeDelete(store, "reports/" + m[1] + ".json");
        }
      }
    }
    // 2. Purge expired hourly rate-limit buckets strictly older than curHourBucket - 1
    const rlKeys = await store.list({ prefix: "rl/", paginate: true });
    for (const k of rlKeys) {
      const m = k.match(/^rl\/(\d+)\//);
      if (m) {
        const b = Number(m[1]);
        if (Number.isFinite(b) && b < curHourBucket - 1) {
          await safeDelete(store, k);
        }
      }
    }
  } catch (_e) {
    // Best-effort maintenance; never fail a player's upload
  }
}

export async function onRequest({ request, env }) {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: securityHeaders({
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "POST, OPTIONS",
        "Access-Control-Allow-Headers": "Content-Type, Content-Encoding",
      }),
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

  const ce = (request.headers.get("content-encoding") || "").toLowerCase().trim();
  const isGzip = ce === "gzip" || ce === "x-gzip";
  if (ce && !isGzip && ce !== "identity") {
    return jsonResp({ ok: false, error: "不支持的 Content-Encoding: " + ce }, 415);
  }

  const contentLen = Number(request.headers.get("content-length") || 0);
  if (contentLen > MAX_WIRE_BYTES + 4096) {
    return jsonResp({ ok: false, error: "报错包超过 512 KB 传输上限" }, 413);
  }

  let wireBytes;
  try {
    wireBytes = await readBodyBytesLimited(request, MAX_WIRE_BYTES + 4096);
  } catch (err) {
    if (err && err.status === 413) {
      return jsonResp({ ok: false, error: "报错包超过 512 KB 传输上限" }, 413);
    }
    return jsonResp({ ok: false, error: "读取上传数据失败" }, 400);
  }

  if (!wireBytes || wireBytes.byteLength === 0) {
    return jsonResp({ ok: false, error: "报错包为空" }, 400);
  }

  let rawText = "";
  const hasGzipMagic = wireBytes.byteLength >= 2 && wireBytes[0] === 0x1f && wireBytes[1] === 0x8b;
  if (isGzip && hasGzipMagic) {
    let plainBytes;
    try {
      plainBytes = await gunzipLimited(wireBytes, MAX_GUNZIP_BYTES);
    } catch (err) {
      if (err && err.status === 413) {
        return jsonResp({ ok: false, error: "解压后体积超过 1.5 MB 上限（已按安全策略拒绝）" }, 413);
      }
      if (err && err.status === 415) {
        return jsonResp({ ok: false, error: "当前运行环境不支持 Gzip 解压" }, 415);
      }
      return jsonResp({ ok: false, error: "Gzip 数据损坏或无法解压" }, 400);
    }
    rawText = new TextDecoder("utf-8").decode(plainBytes);
  } else if (isGzip && looksLikeJsonObjectBytes(wireBytes)) {
    // Edge proxy already transparently decompressed Content-Encoding: gzip before handing body to worker
    if (wireBytes.byteLength > MAX_GUNZIP_BYTES) {
      return jsonResp({ ok: false, error: "解压后体积超过 1.5 MB 上限（已按安全策略拒绝）" }, 413);
    }
    rawText = new TextDecoder("utf-8").decode(wireBytes);
  } else if (isGzip) {
    return jsonResp({ ok: false, error: "Gzip 数据损坏或无法解压" }, 400);
  } else {
    if (wireBytes.byteLength > MAX_PLAIN_BYTES + 4096) {
      return jsonResp({ ok: false, error: "报错包超过 512 KB 上限" }, 413);
    }
    rawText = new TextDecoder("utf-8").decode(wireBytes);
  }

  const encoder = new TextEncoder();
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
  const note = cleanNote(isEnvelope ? payload.note : (report.note || report.user_note || ""));

  if (report.format !== "kr-mp-report-v1") {
    return jsonResp({ ok: false, error: "仅接收 kr-mp-report-v1 格式的报错黑匣子" }, 400);
  }

  try {
    // Salted IP-hash hourly-bucket rate limit (never stores raw IP or unsalted hash)
    const nowMs = Date.now();
    const hourBucket = Math.floor(nowMs / (RATE_TTL_SEC * 1000));
    const ipHash = await sha256HexShort(getRateSalt(env) + ":" + getClientIp(request));
    const rateKey = "rl/" + hourBucket + "/" + ipHash;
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
    const maxStored = isGzip ? MAX_GUNZIP_BYTES : MAX_PLAIN_BYTES;
    if (storedBytes > maxStored) {
      return jsonResp({ ok: false, error: isGzip ? "报错包超过 1.5 MB 解压上限" : "报错包超过 512 KB 上限" }, 413);
    }

    const revTs = String(Math.max(0, REV_TS_MAX - nowMs)).padStart(13, "0");
    const idxKey = "idx/" + revTs + "_" + code + ".json";
    const envObj = (report.env && typeof report.env === "object") ? report.env : {};
    const sumObj = (report._summary && typeof report._summary === "object") ? report._summary : {};
    const netObj = (report.network && typeof report.network === "object") ? report.network : {};
    const matchObj = (report.match && typeof report.match === "object") ? report.match : {};
    const osName = String(envObj.os || sumObj.os || "");
    const modVer = String(envObj.mod_version || sumObj.ver || "");
    const arch = String(normalizeArch(sumObj.arch) || inferArch(envObj, osName) || "");
    const peerVer = String(sumObj.peer_ver || netObj.peer_mod_ver || "");
    const peerOs = String(sumObj.peer_os || netObj.peer_os || "");
    const peerArch = String(
      normalizeArch(sumObj.peer_arch) ||
      normalizeArch(netObj.peer_arch) ||
      inferArch(null, peerOs) ||
      ""
    );
    const mode = String(netObj.mode || matchObj.net_mode || "");
    const matchSeed = Number(
      matchObj.seed ?? (report.blackbox && report.blackbox.cfg && report.blackbox.cfg.seed) ?? 0
    ) || 0;
    const crashTb = (report.crash && typeof report.crash.traceback === "string") ? report.crash.traceback : "";
    const hasCrash = crashTb.length > 0;
    const crashLoc = String(sumObj.crash_loc || (crashTb ? extractCrashLocFallback(crashTb) : "") || "");
    const fingerprint = String(sumObj.fingerprint || "");
    const tags = Array.isArray(sumObj.tags) ? sumObj.tags : [];
    const desyncTick = Number((matchObj.desync && matchObj.desync.tick) || 0) || 0;
    let envNoise = false;
    if (typeof sumObj.env_noise === "boolean") {
      envNoise = sumObj.env_noise;
    } else if (fingerprint.startsWith("ENV_NOISE:")) {
      envNoise = true;
    } else if (tags.includes("ENV_NOISE") || tags.includes("PEER_VERSION_MISMATCH")) {
      envNoise = true;
    } else if (modVer && peerVer && modVer !== peerVer) {
      envNoise = true;
    } else if (hasNonUhModification(report.integrity)) {
      envNoise = true;
    }
    const envNoiseReason = String(
      sumObj.env_noise_reason ||
      (envNoise && modVer && peerVer && modVer !== peerVer ? "peer_version_mismatch" : "") ||
      (envNoise && hasNonUhModification(report.integrity) ? "modified_client_files" : "") ||
      ""
    );
    const summary = {
      code,
      filename: code + ".json",
      received_at: receivedAt,
      bytes: storedBytes,
      mod_ver: modVer,
      ver: modVer,
      reason: String(report.reason || ""),
      mode,
      level_idx: Number(matchObj.level_idx || sumObj.level_idx || 0) || 0,
      level_name: String(matchObj.level_name || sumObj.level || ""),
      seed: matchSeed,
      match_seed: matchSeed,
      pid: Number(matchObj.pid || 0) || 0,
      desync_tick: desyncTick,
      has_crash: hasCrash,
      crash_loc: crashLoc,
      note,
      os: osName,
      arch,
      peer_ver: peerVer,
      peer_os: peerOs,
      peer_arch: peerArch,
      env_noise: envNoise,
      env_noise_reason: envNoiseReason,
      fingerprint,
      fp_hash: String(sumObj.fp_hash || ""),
      desync_first_sub: String(sumObj.desync_first_sub || ""),
      severity: String(sumObj.severity || (hasCrash || desyncTick > 0 ? "critical" : "info")),
      has_blackbox: Boolean(report.blackbox && report.blackbox.cfg),
      compressed: isGzip,
    };

    // Write immutable report object + independent lock-free prefix index object (zero write-race!)
    await Promise.all([
      store.put("reports/" + code + ".json", storedText, 60 * 60 * 24 * 60),
      store.put(idxKey, JSON.stringify(summary), 60 * 60 * 24 * 60),
    ]);

    hits.push(nowMs);
    await store.put(rateKey, JSON.stringify(hits), RATE_TTL_SEC);

    // Low-frequency maintenance sweep to bound storage to MAX_REPORTS and purge stale rl/ hour buckets
    postCounter += 1;
    const cleanupEvery = Number((env && env.CLEANUP_EVERY) || 10);
    if (
      (env && env.FORCE_CLEANUP === "1") ||
      (Number.isFinite(cleanupEvery) && cleanupEvery > 0 && postCounter % cleanupEvery === 0)
    ) {
      await runMaintenanceCleanup(store, hourBucket);
    }

    return jsonResp({
      ok: true,
      code,
      bytes: storedBytes,
      wire_bytes: wireBytes.byteLength,
      compressed: isGzip,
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
