/**
 * eSIM-Matrix Cloudflare Worker End-to-End Encrypted SMS Tunnel & Live Web Dashboard
 *
 * Zero-Knowledge Architecture:
 * - Phone encrypts SMS payload locally with AES-256-GCM.
 * - Cloudflare Worker only relays and caches ciphertext.
 * - Browser decrypts client-side using the secret in URL fragment (#key=...).
 * - The encryption key never reaches Cloudflare's servers.
 */

const AUTH_REFRESH_INTERVAL_MS = 86400 * 1000;
const MAX_STORED_MESSAGES = 35;
const MAX_KV_METADATA_BYTES = 900;

export default {
  async fetch(request, env, ctx) {
    return handleRequest(request, env, ctx);
  },
};

async function handleRequest(request, env, ctx) {
  const kv = env && env.SMS_KV ? env.SMS_KV : null;
  const url = new URL(request.url);
  const path = url.pathname;

  // CORS Headers
  const corsHeaders = {
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type, X-Channel-Id, X-Channel-Token',
  };

  if (request.method === 'OPTIONS') {
    return new Response(null, { headers: corsHeaders });
  }

  try {
    if (path === '/api/push' && request.method === 'POST') {
      return await handlePush(request, kv, corsHeaders);
    }
    if (path === '/api/heartbeat' && request.method === 'POST') {
      return await handleHeartbeat(request, kv, corsHeaders);
    }
    if (path === '/api/poll' && request.method === 'GET') {
      return await handlePoll(request, url, kv, corsHeaders);
    }
    if (path === '/api/stream' && request.method === 'GET') {
      return await handleStream(request, url, kv);
    }
    if (path === '/api/health') {
      return new Response(JSON.stringify({ status: 'ok', time: Date.now() }), {
        headers: {
          'Content-Type': 'application/json',
          'Cache-Control': 'no-store',
          ...corsHeaders,
        },
      });
    }

    // Default: Serve Web Dashboard
    return new Response(renderDashboardHtml(), {
      headers: {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-cache, no-store',
        'X-Frame-Options': 'DENY',
        'X-Content-Type-Options': 'nosniff',
        'Referrer-Policy': 'no-referrer',
        'Content-Security-Policy': "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'",
      },
    });
  } catch (_) {
    return new Response(JSON.stringify({ error: 'internal_error' }), {
      status: 500,
      headers: {
        'Content-Type': 'application/json',
        'Cache-Control': 'no-store',
        ...corsHeaders,
      },
    });
  }
}

// -----------------------------------------------------------------------------
// API Handlers
// -----------------------------------------------------------------------------

function constantTimeEqual(a, b) {
  const left = String(a || '').toLowerCase();
  const right = String(b || '').toLowerCase();
  if (left.length !== right.length) return false;
  let diff = 0;
  for (let i = 0; i < left.length; i++) {
    diff |= left.charCodeAt(i) ^ right.charCodeAt(i);
  }
  return diff === 0;
}

function isValidCipherField(val, maxLen) {
  return typeof val === 'string' && val.length > 0 && val.length <= maxLen;
}

async function verifyAuth(kv, channelId, token, { allowCreate = true } = {}) {
  if (!kv) return false;
  if (!channelId || !token) return false;
  if (!/^[a-zA-Z0-9_-]{4,64}$/.test(channelId)) return false;
  if (!/^[a-fA-F0-9]{64}$/.test(token)) return false;

  const authKey = `auth:${channelId}`;
  let stored = null;
  let refreshedAt = 0;
  if (typeof kv.getWithMetadata === 'function') {
    const res = await kv.getWithMetadata(authKey);
    stored = res ? res.value : null;
    refreshedAt = res && res.metadata && typeof res.metadata.refreshedAt === 'number'
      ? res.metadata.refreshedAt
      : 0;
  } else {
    stored = await kv.get(authKey);
  }

  if (!stored) {
    if (!allowCreate) return false;
    // First write registration binds this channel to the token
    await kv.put(authKey, token.toLowerCase(), {
      expirationTtl: 86400 * 30,
      metadata: { refreshedAt: Date.now() },
    });
    return true;
  }
  const matched = constantTimeEqual(stored, token);
  if (matched && allowCreate && Date.now() - refreshedAt > AUTH_REFRESH_INTERVAL_MS) {
    // Refresh channel ownership TTL at most once per 24h to stay well below
    // Workers KV's 1 write/sec/key limit and Free-tier daily write quotas.
    await kv.put(authKey, stored.toLowerCase(), {
      expirationTtl: 86400 * 30,
      metadata: { refreshedAt: Date.now() },
    });
  }
  return matched;
}

async function parseJsonObject(request) {
  try {
    const parsed = await request.json();
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    return parsed;
  } catch (_) {
    return null;
  }
}

function makeMessageKvKey(channelId, timestamp, id) {
  const clamped = Math.max(0, Math.min(9999999999999, Math.floor(timestamp)));
  const reverseTs = String(9999999999999 - clamped).padStart(13, '0');
  return `m2:${channelId}:${reverseTs}_${id}`;
}

async function handlePush(request, kv, corsHeaders) {
  if (!kv) {
    return new Response(JSON.stringify({ error: 'storage_unconfigured' }), {
      status: 503,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const channelId = request.headers.get('X-Channel-Id');
  const token = request.headers.get('X-Channel-Token');

  if (!channelId || !token) {
    return new Response(JSON.stringify({ error: 'missing_auth_headers' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const authed = await verifyAuth(kv, channelId, token, { allowCreate: true });
  if (!authed) {
    return new Response(JSON.stringify({ error: 'unauthorized_channel' }), {
      status: 403,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const body = await parseJsonObject(request);
  if (!body) {
    return new Response(JSON.stringify({ error: 'invalid_json' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }
  const rawId = typeof body.id === 'string' && /^[a-zA-Z0-9_-]{1,64}$/.test(body.id)
    ? body.id
    : null;
  const id = rawId || `msg_${Date.now()}_${Math.random().toString(36).substring(2, 8)}`;
  const item = {
    id: id,
    iv: body.iv,
    ciphertext: body.ciphertext,
    timestamp: typeof body.timestamp === 'number' && Number.isFinite(body.timestamp)
      ? body.timestamp
      : Date.now(),
  };

  if (!isValidCipherField(item.iv, 128) || !isValidCipherField(item.ciphertext, 32768)) {
    return new Response(JSON.stringify({ error: 'invalid_payload' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  // Write each SMS to an immutable per-message KV key so bursts (<1s apart)
  // never collide on KV's 1 write/sec/key limit or lose concurrent updates.
  // Embed small payloads in KV metadata so /api/poll reads up to 35 SMS in 1 list() call.
  const serialized = JSON.stringify(item);
  const kvKey = makeMessageKvKey(channelId, item.timestamp, id);
  const putOptions = { expirationTtl: 86400 * 7 };
  if (serialized.length <= MAX_KV_METADATA_BYTES) {
    putOptions.metadata = { item };
  }
  await kv.put(kvKey, serialized, putOptions);

  return new Response(JSON.stringify({ success: true, id }), {
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
  });
}

async function handleHeartbeat(request, kv, corsHeaders) {
  if (!kv) {
    return new Response(JSON.stringify({ error: 'storage_unconfigured' }), {
      status: 503,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const channelId = request.headers.get('X-Channel-Id');
  const token = request.headers.get('X-Channel-Token');

  if (!channelId || !token) {
    return new Response(JSON.stringify({ error: 'missing_auth_headers' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const authed = await verifyAuth(kv, channelId, token, { allowCreate: true });
  if (!authed) {
    return new Response(JSON.stringify({ error: 'unauthorized_channel' }), {
      status: 403,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const payload = await parseJsonObject(request);
  if (!payload) {
    return new Response(JSON.stringify({ error: 'invalid_json' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }
  if (!isValidCipherField(payload.iv, 128) || !isValidCipherField(payload.ciphertext, 8192)) {
    return new Response(JSON.stringify({ error: 'invalid_payload' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }
  const hbData = {
    iv: payload.iv,
    ciphertext: payload.ciphertext,
    timestamp: typeof payload.timestamp === 'number' && Number.isFinite(payload.timestamp)
      ? payload.timestamp
      : Date.now(),
  };

  await kv.put(`hb:${channelId}`, JSON.stringify(hbData), { expirationTtl: 3600 });

  return new Response(JSON.stringify({ success: true }), {
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
  });
}

async function handlePoll(request, url, kv, corsHeaders) {
  if (!kv) {
    return new Response(JSON.stringify({ error: 'storage_unconfigured' }), {
      status: 503,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const channelId = url.searchParams.get('channel');
  const token = url.searchParams.get('token');
  const since = parseInt(url.searchParams.get('since') || '0', 10);

  if (!channelId || !token) {
    return new Response(JSON.stringify({ error: 'missing_params' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const authed = await verifyAuth(kv, channelId, token, { allowCreate: false });
  if (!authed) {
    return new Response(JSON.stringify({ error: 'unauthorized_channel' }), {
      status: 403,
      headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
    });
  }

  const byId = new Map();
  if (typeof kv.list === 'function') {
    const listed = await kv.list({
      prefix: `m2:${channelId}:`,
      limit: MAX_STORED_MESSAGES,
    });
    const keys = listed && Array.isArray(listed.keys) ? listed.keys : [];
    for (const entry of keys) {
      let msg = entry && entry.metadata && entry.metadata.item ? entry.metadata.item : null;
      if (!msg && entry && entry.name) {
        msg = await kv.get(entry.name, 'json');
      }
      if (msg && msg.id) {
        if (since && msg.timestamp <= since) continue;
        byId.set(msg.id, msg);
      }
    }
  }

  // Backward-compatible read of pre-upgrade packed array keys (msgs:<channelId>)
  const packed = await kv.get(`msgs:${channelId}`, 'json');
  if (Array.isArray(packed)) {
    for (const msg of packed) {
      if (!msg || !msg.id || byId.has(msg.id)) continue;
      if (since && msg.timestamp <= since) continue;
      byId.set(msg.id, msg);
    }
  }

  const items = Array.from(byId.values())
    .sort((a, b) => (b.timestamp || 0) - (a.timestamp || 0))
    .slice(0, MAX_STORED_MESSAGES);
  const heartbeat = await kv.get(`hb:${channelId}`, 'json');

  return new Response(JSON.stringify({ success: true, items, heartbeat }), {
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...corsHeaders },
  });
}

async function handleStream(request, url, kv) {
  if (!kv) {
    return new Response('storage_unconfigured', { status: 503 });
  }

  const channelId = url.searchParams.get('channel');
  const token = url.searchParams.get('token');

  if (!channelId || !token) {
    return new Response('channel and token required', { status: 400 });
  }

  const authed = await verifyAuth(kv, channelId, token, { allowCreate: false });
  if (!authed) {
    return new Response('unauthorized_channel', { status: 403 });
  }

  // Keep SSE purely within this request's context (Cloudflare Workers forbids
  // cross-request stream writes); live SMS sync runs via /api/poll.
  const encoder = new TextEncoder();
  let pingTimer = null;
  const readable = new ReadableStream({
    start(controller) {
      controller.enqueue(
        encoder.encode(`event: connected\ndata: ${JSON.stringify({ channel: channelId })}\n\n`),
      );
      pingTimer = setInterval(() => {
        try {
          controller.enqueue(encoder.encode(': ping\n\n'));
        } catch (_) {
          if (pingTimer) clearInterval(pingTimer);
        }
      }, 25000);
      request.signal.addEventListener('abort', () => {
        if (pingTimer) clearInterval(pingTimer);
        try { controller.close(); } catch (_) {}
      });
    },
    cancel() {
      if (pingTimer) clearInterval(pingTimer);
    },
  });

  return new Response(readable, {
    headers: {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache, no-store, no-transform',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*',
    },
  });
}

// -----------------------------------------------------------------------------
// Web Dashboard HTML & Client-Side E2EE Decryptor
// -----------------------------------------------------------------------------

function renderDashboardHtml() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
  <title>eSIM-Matrix 实时接码看板</title>
  <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>⚡</text></svg>">
  <style>
    :root {
      --bg: #0b0d13;
      --card-bg: rgba(22, 27, 38, 0.88);
      --card-border: rgba(56, 189, 248, 0.16);
      --card-hover: rgba(56, 189, 248, 0.3);
      --text-main: #f1f5f9;
      --text-muted: #94a3b8;
      --accent: #38bdf8;
      --accent-glow: rgba(56, 189, 248, 0.35);
      --emerald: #10b981;
      --emerald-glow: rgba(16, 185, 129, 0.3);
      --amber: #f59e0b;
      --rose: #f43f5e;
      --font-mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      --font-sans: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "PingFang SC", "Microsoft YaHei", Helvetica, Arial, sans-serif;
    }
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      background-color: var(--bg);
      background-image:
        radial-gradient(circle at 15% 15%, rgba(56, 189, 248, 0.08) 0%, transparent 40%),
        radial-gradient(circle at 85% 85%, rgba(16, 185, 129, 0.06) 0%, transparent 40%);
      color: var(--text-main);
      font-family: var(--font-sans);
      min-height: 100vh;
      display: flex;
      flex-direction: column;
      align-items: center;
      padding: 20px 16px 48px;
    }
    .container { width: 100%; max-width: 760px; }

    /* Top Bar */
    .header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      gap: 12px;
      flex-wrap: wrap;
      padding: 16px 20px;
      background: var(--card-bg);
      backdrop-filter: blur(12px);
      border: 1px solid var(--card-border);
      border-radius: 16px;
      margin-bottom: 14px;
      box-shadow: 0 4px 24px rgba(0,0,0,0.4);
    }
    .brand { display: flex; align-items: center; gap: 10px; font-weight: 700; font-size: 1.15rem; letter-spacing: -0.02em; }
    .brand-icon {
      width: 34px; height: 34px; border-radius: 10px;
      background: linear-gradient(135deg, var(--accent), var(--emerald));
      display: flex; align-items: center; justify-content: center;
      color: #000; font-weight: 900; font-size: 1.2rem;
    }
    .status-badge {
      display: flex; align-items: center; gap: 6px; font-size: 0.82rem; font-weight: 600;
      padding: 5px 11px; border-radius: 999px; background: rgba(16, 185, 129, 0.12);
      border: 1px solid rgba(16, 185, 129, 0.32); color: var(--emerald);
      transition: all 0.2s;
    }
    .status-badge.warn {
      background: rgba(245, 158, 11, 0.12); border-color: rgba(245, 158, 11, 0.35); color: #fbbf24;
    }
    .status-badge.offline {
      background: rgba(244, 63, 94, 0.12); border-color: rgba(244, 63, 94, 0.32); color: var(--rose);
    }
    .status-dot { width: 8px; height: 8px; border-radius: 50%; background: currentColor; box-shadow: 0 0 8px currentColor; flex-shrink: 0; }

    /* Meta strip */
    .meta-bar {
      display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 10px;
      margin-bottom: 14px; padding: 0 2px; font-size: 0.82rem; color: var(--text-muted);
    }
    .chip {
      background: rgba(255,255,255,0.04); border: 1px solid rgba(255,255,255,0.08);
      padding: 5px 10px; border-radius: 8px; display: inline-flex; align-items: center; gap: 6px;
      cursor: pointer; transition: all 0.2s;
    }
    .chip:hover { border-color: var(--accent); color: var(--text-main); }
    .controls { display: flex; flex-wrap: wrap; gap: 6px; }
    .btn-ctrl {
      background: rgba(255,255,255,0.02); border: 1px solid rgba(255,255,255,0.12);
      color: var(--text-muted); padding: 5px 10px; border-radius: 8px;
      cursor: pointer; font-size: 0.79rem; display: inline-flex; align-items: center; gap: 4px;
      transition: all 0.2s;
    }
    .btn-ctrl:hover, .btn-ctrl.active { border-color: var(--accent); color: var(--accent); background: rgba(56, 189, 248, 0.08); }
    .btn-ctrl.spinning .spin-icon { display: inline-block; animation: spin 0.7s linear infinite; }
    @keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }

    /* Security banner */
    .sec-banner {
      background: rgba(16, 185, 129, 0.08); border: 1px solid rgba(16, 185, 129, 0.25);
      border-radius: 12px; padding: 10px 14px; margin-bottom: 14px; font-size: 0.82rem;
      display: flex; align-items: center; justify-content: space-between; gap: 8px; color: #a7f3d0;
    }
    .sec-banner.warn {
      background: rgba(245, 158, 11, 0.08); border-color: rgba(245, 158, 11, 0.3); color: #fde68a;
    }
    .btn-link { background: none; border: none; color: inherit; font-weight: 700; text-decoration: underline; cursor: pointer; flex-shrink: 0; }

    /* Search & Filter Toolbar */
    .toolbar {
      background: var(--card-bg);
      border: 1px solid var(--card-border);
      border-radius: 14px;
      padding: 12px 14px;
      margin-bottom: 16px;
      display: flex;
      flex-direction: column;
      gap: 10px;
    }
    .search-row { display: flex; gap: 8px; align-items: center; }
    .search-wrap { position: relative; flex: 1; }
    .search-input {
      width: 100%;
      padding: 8px 32px 8px 34px;
      background: rgba(11, 13, 19, 0.8);
      border: 1px solid rgba(255,255,255,0.12);
      border-radius: 10px;
      color: var(--text-main);
      font-size: 0.85rem;
      outline: none;
      transition: border-color 0.2s;
    }
    .search-input:focus { border-color: var(--accent); }
    .search-input::placeholder { color: #64748b; }
    .search-icon {
      position: absolute; left: 10px; top: 50%; transform: translateY(-50%);
      font-size: 0.85rem; color: var(--text-muted); pointer-events: none;
    }
    .search-clear {
      position: absolute; right: 6px; top: 50%; transform: translateY(-50%);
      background: transparent; border: none; color: var(--text-muted);
      cursor: pointer; font-size: 0.9rem; padding: 2px 6px; display: none;
    }
    .search-clear.show { display: inline-block; }
    .search-clear:hover { color: #fff; }
    .filter-row {
      display: flex; align-items: center; justify-content: space-between;
      flex-wrap: wrap; gap: 8px;
    }
    .filter-chips { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }
    .filter-chip {
      background: rgba(255,255,255,0.04);
      border: 1px solid rgba(255,255,255,0.1);
      color: var(--text-muted);
      padding: 4px 10px;
      border-radius: 999px;
      font-size: 0.77rem;
      cursor: pointer;
      transition: all 0.2s;
    }
    .filter-chip:hover { border-color: var(--accent); color: var(--text-main); }
    .filter-chip.active {
      background: rgba(56, 189, 248, 0.16);
      border-color: var(--accent);
      color: var(--accent);
      font-weight: 600;
    }
    .toolbar-meta {
      font-size: 0.76rem; color: var(--text-muted);
      display: flex; align-items: center; gap: 8px;
    }

    /* SMS Card */
    .sms-list { display: flex; flex-direction: column; gap: 14px; }
    .card {
      background: var(--card-bg);
      border: 1px solid var(--card-border);
      border-radius: 16px;
      padding: 18px 20px;
      backdrop-filter: blur(12px);
      box-shadow: 0 4px 20px rgba(0,0,0,0.3);
      position: relative;
      transition: transform 0.2s, border-color 0.2s;
      animation: fadeIn 0.25s ease-out;
    }
    .card:hover { border-color: var(--card-hover); }
    @keyframes fadeIn {
      from { opacity: 0; transform: translateY(-6px); }
      to { opacity: 1; transform: translateY(0); }
    }
    .card-head {
      display: flex; justify-content: space-between; align-items: center; gap: 10px; flex-wrap: wrap;
      margin-bottom: 12px;
    }
    .sender-group { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; }
    .sender { font-size: 1.02rem; font-weight: 700; color: #fff; }
    .slot-tag {
      font-size: 0.72rem; padding: 2px 7px; border-radius: 5px;
      background: rgba(56, 189, 248, 0.14); color: var(--accent); border: 1px solid rgba(56, 189, 248, 0.3);
    }
    .card-head-right { display: flex; align-items: center; gap: 8px; }
    .time { font-size: 0.78rem; color: var(--text-muted); }
    .btn-copy-body {
      background: rgba(255,255,255,0.04);
      border: 1px solid rgba(255,255,255,0.12);
      color: var(--text-muted);
      padding: 3px 8px;
      border-radius: 6px;
      font-size: 0.74rem;
      cursor: pointer;
      transition: all 0.2s;
    }
    .btn-copy-body:hover { border-color: var(--accent); color: var(--accent); }
    .btn-copy-body.copied { border-color: var(--emerald); color: var(--emerald); }

    /* Big OTP Highlight Box */
    .otp-box {
      background: rgba(15, 23, 42, 0.78);
      border: 1px dashed rgba(56, 189, 248, 0.42);
      border-radius: 12px;
      padding: 13px 16px;
      margin-bottom: 12px;
      display: flex;
      justify-content: space-between;
      align-items: center;
      gap: 12px;
    }
    .otp-code {
      font-family: var(--font-mono);
      font-size: 1.8rem;
      font-weight: 800;
      letter-spacing: 0.16em;
      color: #38bdf8;
      text-shadow: 0 0 16px var(--accent-glow);
      user-select: all;
    }
    .btn-copy {
      background: linear-gradient(135deg, #0284c7, #0ea5e9);
      color: #fff;
      border: none;
      padding: 8px 16px;
      border-radius: 8px;
      font-weight: 700;
      font-size: 0.86rem;
      cursor: pointer;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      flex-shrink: 0;
      box-shadow: 0 2px 10px rgba(14, 165, 233, 0.3);
      transition: all 0.2s;
    }
    .btn-copy:hover { transform: translateY(-1px); box-shadow: 0 4px 14px rgba(14, 165, 233, 0.5); }
    .btn-copy.copied {
      background: linear-gradient(135deg, #059669, #10b981);
      box-shadow: 0 2px 10px rgba(16, 185, 129, 0.4);
    }

    .sms-body {
      color: #cbd5e1;
      font-size: 0.92rem;
      line-height: 1.6;
      word-break: break-word;
      white-space: pre-wrap;
      background: rgba(0,0,0,0.2);
      padding: 10px 12px;
      border-radius: 8px;
      border-left: 3px solid rgba(56, 189, 248, 0.4);
    }
    .highlight-otp {
      background: rgba(56, 189, 248, 0.25);
      color: #38bdf8;
      font-weight: 700;
      padding: 1px 4px;
      border-radius: 4px;
    }

    /* Empty state */
    .empty-state {
      text-align: center;
      padding: 56px 20px;
      color: var(--text-muted);
    }
    .pulse-ring {
      width: 56px; height: 56px; border-radius: 50%;
      border: 2px solid var(--accent); margin: 0 auto 16px;
      animation: pulse 2s infinite cubic-bezier(0.4, 0, 0.6, 1);
      display: flex; align-items: center; justify-content: center;
      color: var(--accent); font-size: 1.5rem;
    }
    @keyframes pulse {
      0%, 100% { transform: scale(1); opacity: 0.6; }
      50% { transform: scale(1.15); opacity: 1; }
    }

    .footer-hints {
      margin-top: 22px;
      text-align: center;
      font-size: 0.74rem;
      color: #64748b;
    }

    /* Modal */
    .modal-backdrop {
      position: fixed; inset: 0; background: rgba(0,0,0,0.7);
      backdrop-filter: blur(6px); display: none; align-items: center; justify-content: center;
      padding: 16px; z-index: 100;
    }
    .modal-backdrop.show { display: flex; }
    .modal {
      background: #181d28; border: 1px solid var(--card-border); border-radius: 18px;
      max-width: 480px; width: 100%; padding: 24px; box-shadow: 0 10px 40px rgba(0,0,0,0.6);
    }
    .modal h3 { margin-bottom: 12px; font-size: 1.15rem; color: #fff; }
    .modal p { font-size: 0.88rem; color: var(--text-muted); line-height: 1.5; margin-bottom: 16px; }
    .input-group { margin-bottom: 16px; }
    .input-group label { display: block; font-size: 0.8rem; color: var(--text-muted); margin-bottom: 6px; font-weight: 600; }
    .input-control {
      width: 100%; padding: 10px 12px; background: #0c0e14; border: 1px solid rgba(255,255,255,0.15);
      border-radius: 8px; color: #fff; font-family: var(--font-mono); font-size: 0.88rem;
    }
    .input-control:focus { outline: none; border-color: var(--accent); }
    .modal-actions { display: flex; justify-content: flex-end; gap: 10px; }
    .btn-secondary { background: rgba(255,255,255,0.08); color: #cbd5e1; border: none; padding: 8px 14px; border-radius: 8px; cursor: pointer; }
    .btn-primary { background: var(--accent); color: #000; font-weight: 700; border: none; padding: 8px 18px; border-radius: 8px; cursor: pointer; }

    /* Toast */
    .toast {
      position: fixed; bottom: 24px; left: 50%; transform: translateX(-50%) translateY(100px);
      background: #10b981; color: #000; font-weight: 700; padding: 10px 20px; border-radius: 999px;
      box-shadow: 0 4px 20px var(--emerald-glow); opacity: 0; transition: all 0.3s cubic-bezier(0.18, 0.89, 0.32, 1.28);
      z-index: 999; pointer-events: none;
    }
    .toast.show { transform: translateX(-50%) translateY(0); opacity: 1; }
  </style>
</head>
<body>
  <div class="container">
    <!-- Header -->
    <header class="header">
      <div class="brand">
        <div class="brand-icon">⚡</div>
        <span>eSIM-Matrix</span>
      </div>
      <div id="deviceStatus" class="status-badge warn" title="通道实时连接状态">
        <span class="status-dot"></span>
        <span id="deviceStatusText">正在连接...</span>
      </div>
    </header>

    <!-- Meta / Controls Bar -->
    <div class="meta-bar">
      <div class="chip" id="channelChip" title="点击复制完整专属接码链接">
        <span>🔗 通道:</span>
        <strong id="channelName">未配置</strong>
      </div>
      <div class="controls">
        <button id="btnRefresh" class="btn-ctrl" title="立即刷新 (快捷键 R)"><span class="spin-icon">🔄</span> 刷新</button>
        <button id="btnAutoCopy" class="btn-ctrl" title="新验证码到达时自动复制到剪贴板">⚡ 自动复制</button>
        <button id="btnSound" class="btn-ctrl active" title="新短信提示音">🔊 声音</button>
        <button id="btnNotify" class="btn-ctrl" title="浏览器桌面通知">🔔 桌面提醒</button>
        <button id="btnClearView" class="btn-ctrl" title="仅清空当前界面视图（不删云端记录）">🧹 清屏</button>
        <button id="btnKey" class="btn-ctrl" title="配置解密密钥">🔑 密钥</button>
      </div>
    </div>

    <!-- Security Banner -->
    <div id="secBanner" class="sec-banner">
      <div style="display:flex;align-items:center;gap:6px;">
        <span>🔒</span>
        <span id="secBannerText">端到端零知识解密已激活 (AES-256-GCM)</span>
      </div>
      <button class="btn-link" id="btnChangeKey">更换</button>
    </div>

    <!-- Search & Filter Toolbar -->
    <section class="toolbar" aria-label="搜索与筛选">
      <div class="search-row">
        <div class="search-wrap">
          <span class="search-icon">🔍</span>
          <input type="text" id="searchInput" class="search-input" placeholder="搜索号码、验证码、运营商或短信内容... (按 / 聚焦)" autocomplete="off">
          <button type="button" id="btnSearchClear" class="search-clear" title="清除搜索">✕</button>
        </div>
      </div>
      <div class="filter-row">
        <div class="filter-chips" id="filterChips"></div>
        <div class="toolbar-meta">
          <span id="msgCountMeta">共 0 条</span>
          <button type="button" class="btn-link" id="btnRestoreView" style="display:none;color:var(--accent);font-size:0.76rem;">恢复全部</button>
        </div>
      </div>
    </section>

    <!-- Live SMS Cards -->
    <main class="sms-list" id="smsContainer">
      <div class="empty-state" id="emptyState">
        <div class="pulse-ring">📡</div>
        <p><strong id="emptyTitle">等待新短信送达...</strong></p>
        <p id="emptyDesc" style="font-size:0.82rem;margin-top:6px;">当手机收到新短信或来电时，将通过加密隧道自动推送并在此实时解密</p>
      </div>
    </main>

    <div class="footer-hints">
      快捷键：<code>/</code> 搜索 · <code>R</code> 刷新 · <code>Esc</code> 清除/关闭 · 端到端加密，密钥仅保存在本地浏览器
    </div>
  </div>

  <!-- Key Setup Modal -->
  <div class="modal-backdrop" id="keyModal">
    <div class="modal">
      <h3>🔑 配置隧道解密密钥</h3>
      <p>
        根据零知识架构，CF Worker 云端只存储不可读的密文。请从 App 中复制并输入本通道的解密密钥（支持 64 位 Hex 或 Base64）：
      </p>
      <div class="input-group">
        <label for="inputKey">Channel Secret (AES-256 密钥)</label>
        <input type="password" id="inputKey" class="input-control" placeholder="如: 7f8a9b... 或 Base64" autocomplete="off">
      </div>
      <p style="font-size:0.75rem;color:#64748b;">
        * 该密钥仅保留在您当前浏览器的内存/Hash中，绝对不会发送到 Cloudflare 服务器。
      </p>
      <div class="modal-actions">
        <button class="btn-secondary" id="btnCancelModal">取消</button>
        <button class="btn-primary" id="btnSaveKey">保存并解密</button>
      </div>
    </div>
  </div>

  <div class="toast" id="toast">已复制到剪贴板</div>

  <script>
    // -------------------------------------------------------------------------
    // Client-side E2EE Core, Real-time Polling, Search/Filter & UX Helpers
    // -------------------------------------------------------------------------
    const BASE_TITLE = 'eSIM-Matrix 实时接码看板';
    const PREF_KEY = 'esim_matrix_sms_prefs_v1';

    function loadPrefs() {
      try {
        return JSON.parse(localStorage.getItem(PREF_KEY) || '{}') || {};
      } catch (_) {
        return {};
      }
    }
    function savePrefs(patch) {
      try {
        const next = { ...loadPrefs(), ...patch };
        localStorage.setItem(PREF_KEY, JSON.stringify(next));
      } catch (_) {}
    }

    const savedPrefs = loadPrefs();
    const state = {
      channel: '',
      keyRaw: '',
      cryptoKey: null,
      tokenHex: '',
      soundEnabled: savedPrefs.soundEnabled !== false,
      autoCopyOtp: savedPrefs.autoCopyOtp === true,
      notifyEnabled: savedPrefs.notifyEnabled === true && 'Notification' in window && Notification.permission === 'granted',
      onlyOtp: false,
      slotFilter: 'all',
      searchQuery: '',
      clearedBefore: 0,
      unreadCount: 0,
      latestOtp: '',
      seenIds: new Set(),
      items: [],
      byId: new Map(),
      initialPollDone: false,
      pollInFlight: false,
      consecutiveFailures: 0,
      lastPollOkAt: 0,
      lastHeartbeat: null,
      lastHeartbeatMeta: null,
      pollTimer: null,
    };

    // DOM Elements
    const dom = {
      channelName: document.getElementById('channelName'),
      channelChip: document.getElementById('channelChip'),
      deviceStatus: document.getElementById('deviceStatus'),
      deviceStatusText: document.getElementById('deviceStatusText'),
      secBanner: document.getElementById('secBanner'),
      secBannerText: document.getElementById('secBannerText'),
      smsContainer: document.getElementById('smsContainer'),
      emptyState: document.getElementById('emptyState'),
      emptyTitle: document.getElementById('emptyTitle'),
      emptyDesc: document.getElementById('emptyDesc'),
      searchInput: document.getElementById('searchInput'),
      btnSearchClear: document.getElementById('btnSearchClear'),
      filterChips: document.getElementById('filterChips'),
      msgCountMeta: document.getElementById('msgCountMeta'),
      btnRestoreView: document.getElementById('btnRestoreView'),
      btnRefresh: document.getElementById('btnRefresh'),
      btnAutoCopy: document.getElementById('btnAutoCopy'),
      btnSound: document.getElementById('btnSound'),
      btnNotify: document.getElementById('btnNotify'),
      btnClearView: document.getElementById('btnClearView'),
      btnKey: document.getElementById('btnKey'),
      btnChangeKey: document.getElementById('btnChangeKey'),
      keyModal: document.getElementById('keyModal'),
      inputKey: document.getElementById('inputKey'),
      btnCancelModal: document.getElementById('btnCancelModal'),
      btnSaveKey: document.getElementById('btnSaveKey'),
      toast: document.getElementById('toast'),
    };

    // Synthesized Audio chime (reuse single AudioContext to avoid browser limit exhaustion)
    let sharedAudioCtx = null;
    function playChime() {
      if (!state.soundEnabled) return;
      try {
        const AudioCtx = window.AudioContext || window.webkitAudioContext;
        if (!AudioCtx) return;
        if (!sharedAudioCtx || sharedAudioCtx.state === 'closed') {
          sharedAudioCtx = new AudioCtx();
        }
        if (sharedAudioCtx.state === 'suspended') {
          sharedAudioCtx.resume().catch(() => {});
        }
        const ctx = sharedAudioCtx;
        const osc = ctx.createOscillator();
        const gain = ctx.createGain();
        osc.type = 'sine';
        osc.frequency.setValueAtTime(587.33, ctx.currentTime);
        osc.frequency.exponentialRampToValueAtTime(880, ctx.currentTime + 0.12);
        gain.gain.setValueAtTime(0.2, ctx.currentTime);
        gain.gain.exponentialRampToValueAtTime(0.001, ctx.currentTime + 0.4);
        osc.connect(gain);
        gain.connect(ctx.destination);
        osc.start();
        osc.stop(ctx.currentTime + 0.45);
      } catch (_) {}
    }

    let toastTimer = null;
    function showToast(text) {
      dom.toast.textContent = text;
      dom.toast.classList.add('show');
      if (toastTimer) clearTimeout(toastTimer);
      toastTimer = setTimeout(() => dom.toast.classList.remove('show'), 2200);
    }

    async function copyText(text) {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        try {
          await navigator.clipboard.writeText(text);
          return true;
        } catch (_) {}
      }
      try {
        const ta = document.createElement('textarea');
        ta.value = text;
        ta.setAttribute('readonly', '');
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        const ok = document.execCommand('copy');
        document.body.removeChild(ta);
        return ok;
      } catch (_) {
        return false;
      }
    }

    // WebCrypto Helpers
    async function sha256Hex(buffer) {
      const digest = await crypto.subtle.digest('SHA-256', buffer);
      return Array.from(new Uint8Array(digest)).map(b => b.toString(16).padStart(2, '0')).join('');
    }

    function parseKeyBytes(str) {
      const clean = str.trim();
      if (/^[a-fA-F0-9]{64}$/.test(clean)) {
        const arr = new Uint8Array(32);
        for (let i = 0; i < 32; i++) arr[i] = parseInt(clean.substr(i * 2, 2), 16);
        return arr;
      }
      try {
        const bin = atob(clean);
        if (bin.length === 32) {
          const arr = new Uint8Array(32);
          for (let i = 0; i < 32; i++) arr[i] = bin.charCodeAt(i);
          return arr;
        }
      } catch (_) {}
      return null;
    }

    function base64ToUint8(b64) {
      const bin = atob(b64);
      const arr = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) arr[i] = bin.charCodeAt(i);
      return arr;
    }

    async function initCryptoKey(keyBytes) {
      return await crypto.subtle.importKey(
        'raw',
        keyBytes,
        { name: 'AES-GCM' },
        false,
        ['decrypt']
      );
    }

    async function decryptPayload(ivBase64, ciphertextBase64) {
      if (!state.cryptoKey) throw new Error('no_key');
      const iv = base64ToUint8(ivBase64);
      const data = base64ToUint8(ciphertextBase64);
      const decrypted = await crypto.subtle.decrypt(
        { name: 'AES-GCM', iv },
        state.cryptoKey,
        data
      );
      const text = new TextDecoder('utf-8').decode(decrypted);
      return JSON.parse(text);
    }

    // Regular Expression for 4-8 digit OTP
    function extractOtp(body) {
      if (!body) return null;
      // Keywords check (apply ASCII word boundary only to Latin keywords; double-escaped inside template literal)
      const kw = /(?:验证码|校验码|动态码|(?:code|otp|verification|pin)\\b)[^0-9]{0,12}([0-9]{4,8})\\b/i.exec(body);
      if (kw && kw[1]) return kw[1];
      // Standalone numbers
      const stand = /(?<![0-9+-])([0-9]{4,8})(?![0-9])/g;
      let match;
      while ((match = stand.exec(body)) !== null) {
        if (!/(?:19[0-9]{2}|20[0-2][0-9])/.test(match[1])) {
          return match[1];
        }
      }
      return null;
    }

    function formatTime(epoch) {
      if (!epoch) return '';
      const diff = Math.floor((Date.now() - epoch) / 1000);
      if (diff < 15) return '刚刚';
      if (diff < 60) return diff + '秒前';
      if (diff < 3600) return Math.floor(diff / 60) + '分钟前';
      if (diff < 86400) return Math.floor(diff / 3600) + '小时前';
      const d = new Date(epoch);
      return (d.getMonth() + 1) + '/' + d.getDate() + ' ' + d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
    }

    function escapeHtml(str) {
      return String(str || '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
    }

    function getSlotLabel(msg) {
      const slotStr = msg.slot ? \`SIM \${msg.slot}\` : '';
      const carrierStr = msg.carrier ? \` · \${msg.carrier}\` : '';
      return (slotStr + carrierStr).trim();
    }

    function updateDocumentTitle() {
      if (state.unreadCount > 0) {
        const otpHint = state.latestOtp ? \` 验证码 \${state.latestOtp}\` : ' 新短信';
        document.title = \`(\${state.unreadCount})\${otpHint} - eSIM-Matrix\`;
      } else {
        document.title = BASE_TITLE;
      }
    }

    function updateStatusBadge(kind, text, tooltip) {
      dom.deviceStatus.className = kind === 'ok'
        ? 'status-badge'
        : kind === 'warn'
          ? 'status-badge warn'
          : 'status-badge offline';
      dom.deviceStatusText.textContent = text;
      if (tooltip) dom.deviceStatus.title = tooltip;
    }

    function refreshLiveStatus() {
      if (!state.cryptoKey) {
        updateStatusBadge('warn', '未配置密钥', '请先配置通道 AES-256 解密密钥');
        return;
      }
      if (state.consecutiveFailures >= 2) {
        updateStatusBadge('offline', '连接异常 · 重试中', '轮询云端通道失败，正在自动重连');
        return;
      }
      if (state.lastHeartbeat && (Date.now() - (state.lastHeartbeat.timestamp || 0)) < 90000) {
        let detail = '备用机在线';
        const meta = state.lastHeartbeatMeta;
        if (meta && meta.battery) detail += \` · \${meta.battery}%\`;
        if (meta && meta.carrier) detail += \` · \${meta.carrier}\`;
        updateStatusBadge('ok', detail, '已收到设备实时心跳');
        return;
      }
      if (state.lastPollOkAt > 0) {
        const newestTs = state.items.length > 0 ? state.items[0].timestamp : 0;
        const activeHint = newestTs ? \` · \${formatTime(newestTs)}收信\` : '';
        updateStatusBadge(
          'ok',
          \`实时监听中\${activeHint}\`,
          \`上次同步：\${new Date(state.lastPollOkAt).toLocaleTimeString()}\`
        );
      }
    }

    function getVisibleItems() {
      const q = state.searchQuery.trim().toLowerCase();
      return state.items.filter((msg) => {
        if (state.clearedBefore && (msg.timestamp || 0) <= state.clearedBefore) return false;
        if (state.onlyOtp && !msg._otp) return false;
        if (state.slotFilter !== 'all' && msg._slotLabel !== state.slotFilter) return false;
        if (q) {
          const hay = \`\${msg.sender || ''} \${msg.body || ''} \${msg._otp || ''} \${msg._slotLabel || ''}\`.toLowerCase();
          if (!hay.includes(q)) return false;
        }
        return true;
      });
    }

    function renderFilterChips() {
      const nonCleared = state.items.filter((m) => !state.clearedBefore || (m.timestamp || 0) > state.clearedBefore);
      const otpCount = nonCleared.filter((m) => Boolean(m._otp)).length;
      const slotCounts = new Map();
      for (const m of nonCleared) {
        if (m._slotLabel) {
          slotCounts.set(m._slotLabel, (slotCounts.get(m._slotLabel) || 0) + 1);
        }
      }
      if (state.slotFilter !== 'all' && !slotCounts.has(state.slotFilter)) {
        state.slotFilter = 'all';
      }

      const parts = [];
      parts.push(\`<button type="button" class="filter-chip \${!state.onlyOtp && state.slotFilter === 'all' ? 'active' : ''}" data-filter-type="reset">全部 (\${nonCleared.length})</button>\`);
      parts.push(\`<button type="button" class="filter-chip \${state.onlyOtp ? 'active' : ''}" data-filter-type="otp">仅验证码 (\${otpCount})</button>\`);
      for (const [slotLabel, count] of slotCounts.entries()) {
        const active = state.slotFilter === slotLabel ? 'active' : '';
        parts.push(\`<button type="button" class="filter-chip \${active}" data-filter-type="slot" data-slot="\${escapeHtml(slotLabel)}">\${escapeHtml(slotLabel)} (\${count})</button>\`);
      }
      dom.filterChips.innerHTML = parts.join('');
    }

    function buildCardHtml(msg) {
      const otp = msg._otp;
      let bodyHtml = escapeHtml(msg.body);
      if (otp) {
        const escapedOtp = escapeHtml(otp);
        bodyHtml = bodyHtml.split(escapedOtp).join('<span class="highlight-otp">' + escapedOtp + '</span>');
      }
      const otpHtml = otp
        ? \`
          <div class="otp-box">
            <span class="otp-code">\${escapeHtml(otp.split('').join(' '))}</span>
            <button class="btn-copy" type="button" data-action="copy-otp" data-otp="\${escapeHtml(otp)}">
              <span>📋</span> 复制
            </button>
          </div>
        \`
        : '';
      const slotTag = msg._slotLabel
        ? \`<span class="slot-tag">\${escapeHtml(msg._slotLabel)}</span>\`
        : '';
      const timeTitle = escapeHtml(new Date(msg.timestamp).toLocaleString());

      return \`
        <article class="card" data-id="\${escapeHtml(msg.id)}">
          <div class="card-head">
            <div class="sender-group">
              <span class="sender">\${escapeHtml(msg.sender || '未知号码')}</span>
              \${slotTag}
            </div>
            <div class="card-head-right">
              <span class="time" data-ts="\${Number(msg.timestamp) || 0}" title="\${timeTitle}">\${escapeHtml(formatTime(msg.timestamp))}</span>
              <button class="btn-copy-body" type="button" data-action="copy-body" data-id="\${escapeHtml(msg.id)}" title="复制整条短信内容">📄 复制全文</button>
            </div>
          </div>
          \${otpHtml}
          <div class="sms-body">\${bodyHtml}</div>
        </article>
      \`;
    }

    function renderList() {
      renderFilterChips();
      const visible = getVisibleItems();
      const totalNonCleared = state.items.filter((m) => !state.clearedBefore || (m.timestamp || 0) > state.clearedBefore).length;
      dom.msgCountMeta.textContent = visible.length === totalNonCleared
        ? \`共 \${visible.length} 条\`
        : \`显示 \${visible.length} / \${totalNonCleared} 条\`;
      dom.btnRestoreView.style.display = state.clearedBefore > 0 ? 'inline' : 'none';

      if (visible.length === 0) {
        const hasFilter = Boolean(state.searchQuery.trim()) || state.onlyOtp || state.slotFilter !== 'all';
        dom.emptyTitle.textContent = hasFilter
          ? '没有匹配的短信记录'
          : state.clearedBefore > 0
            ? '当前视图已清空'
            : '等待新短信送达...';
        dom.emptyDesc.textContent = hasFilter
          ? '尝试清空关键词或切换筛选条件'
          : state.clearedBefore > 0
            ? '新到达的短信会继续实时显示，也可点击右上角「恢复全部」查看历史'
            : '当手机收到新短信或来电时，将通过加密隧道自动推送并在此实时解密';
        dom.emptyState.style.display = '';
        dom.smsContainer.innerHTML = '';
        dom.smsContainer.appendChild(dom.emptyState);
        return;
      }

      dom.emptyState.style.display = 'none';
      dom.smsContainer.innerHTML = visible.map(buildCardHtml).join('');
    }

    function refreshRelativeTimes() {
      const nodes = dom.smsContainer.querySelectorAll('.time[data-ts]');
      for (const el of nodes) {
        const ts = Number(el.getAttribute('data-ts'));
        if (ts > 0) el.textContent = formatTime(ts);
      }
      refreshLiveStatus();
    }

    dom.smsContainer.addEventListener('click', async (event) => {
      const btn = event.target && event.target.closest ? event.target.closest('button[data-action]') : null;
      if (!btn) return;
      const action = btn.getAttribute('data-action');
      if (action === 'copy-otp') {
        const code = btn.getAttribute('data-otp');
        if (!code) return;
        const ok = await copyText(code);
        if (ok) {
          btn.innerHTML = '<span>✓</span> 已复制';
          btn.classList.add('copied');
          showToast('验证码 ' + code + ' 已复制');
          setTimeout(() => {
            btn.innerHTML = '<span>📋</span> 复制';
            btn.classList.remove('copied');
          }, 2000);
        }
      } else if (action === 'copy-body') {
        const id = btn.getAttribute('data-id');
        const msg = id ? state.byId.get(id) : null;
        if (!msg) return;
        const ok = await copyText(msg.body || '');
        if (ok) {
          btn.textContent = '✓ 已复制';
          btn.classList.add('copied');
          showToast('已复制整条短信');
          setTimeout(() => {
            btn.textContent = '📄 复制全文';
            btn.classList.remove('copied');
          }, 1800);
        }
      }
    });

    dom.filterChips.addEventListener('click', (event) => {
      const chip = event.target && event.target.closest ? event.target.closest('.filter-chip') : null;
      if (!chip) return;
      const type = chip.getAttribute('data-filter-type');
      if (type === 'reset') {
        state.onlyOtp = false;
        state.slotFilter = 'all';
      } else if (type === 'otp') {
        state.onlyOtp = !state.onlyOtp;
      } else if (type === 'slot') {
        const slot = chip.getAttribute('data-slot') || 'all';
        state.slotFilter = state.slotFilter === slot ? 'all' : slot;
      }
      renderList();
    });

    // Ingest & Process Encrypted Item
    async function processEncryptedItem(item, isNewArrival = false) {
      if (!item || !item.id || state.seenIds.has(item.id)) return false;
      state.seenIds.add(item.id);

      try {
        const decrypted = await decryptPayload(item.iv, item.ciphertext);
        decrypted.id = item.id;
        decrypted.timestamp = item.timestamp || decrypted.timestamp || Date.now();
        decrypted._otp = decrypted.otp || extractOtp(decrypted.body);
        decrypted._slotLabel = getSlotLabel(decrypted);

        state.byId.set(decrypted.id, decrypted);
        state.items.push(decrypted);
        state.items.sort((a, b) => (b.timestamp || 0) - (a.timestamp || 0));

        if (isNewArrival) {
          playChime();
          const otp = decrypted._otp;
          if (document.hidden) {
            state.unreadCount += 1;
            if (otp) state.latestOtp = otp;
            updateDocumentTitle();
          } else if (state.autoCopyOtp && otp) {
            const copied = await copyText(otp);
            if (copied) showToast('⚡ 已自动复制验证码 ' + otp);
          }
          if (state.notifyEnabled && 'Notification' in window && Notification.permission === 'granted') {
            new Notification('⚡ 新验证码: ' + (otp || decrypted.sender || '新短信'), {
              body: decrypted.body,
              icon: 'data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>⚡</text></svg>'
            });
          }
        }
        return true;
      } catch (e) {
        console.warn('Decryption failed for item', item.id, e);
        return false;
      }
    }

    function scheduleNextPoll() {
      if (state.pollTimer) clearTimeout(state.pollTimer);
      if (!state.cryptoKey) return;
      const delayMs = document.hidden ? 15000 : 5000;
      state.pollTimer = setTimeout(async () => {
        await pollRecent(false);
        scheduleNextPoll();
      }, delayMs);
    }

    async function pollRecent(manual = false) {
      if (!state.channel || !state.tokenHex || state.pollInFlight) return;
      state.pollInFlight = true;
      if (manual) dom.btnRefresh.classList.add('spinning');
      try {
        const resp = await fetch(\`/api/poll?channel=\${encodeURIComponent(state.channel)}&token=\${encodeURIComponent(state.tokenHex)}\`);
        if (resp.status === 403) {
          state.consecutiveFailures = 0;
          if (state.items.length === 0) {
            updateStatusBadge('warn', '等待首条短信激活', '尚未收到手机首次推送，或当前通道密钥不匹配');
          } else {
            updateStatusBadge('offline', '鉴权失败 (403)', '请核对通道 ID 与解密密钥');
          }
          if (manual) showToast('等待手机首次推送或请核对密钥');
          return;
        }
        if (!resp.ok) {
          state.consecutiveFailures += 1;
          refreshLiveStatus();
          if (manual) showToast('刷新失败：HTTP ' + resp.status);
          return;
        }
        const res = await resp.json();
        state.consecutiveFailures = 0;
        state.lastPollOkAt = Date.now();

        let added = 0;
        if (res.items && Array.isArray(res.items)) {
          const sorted = [...res.items].sort((a, b) => (a.timestamp || 0) - (b.timestamp || 0));
          const notifyNew = Boolean(state.initialPollDone);
          for (const item of sorted) {
            const ok = await processEncryptedItem(item, notifyNew);
            if (ok) added += 1;
          }
          state.initialPollDone = true;
        }
        if (res.heartbeat) {
          state.lastHeartbeat = res.heartbeat;
          try {
            state.lastHeartbeatMeta = await decryptPayload(res.heartbeat.iv, res.heartbeat.ciphertext);
          } catch (_) {
            state.lastHeartbeatMeta = null;
          }
        } else {
          state.lastHeartbeat = null;
          state.lastHeartbeatMeta = null;
        }
        if (added > 0 || manual || state.items.length === 0) {
          renderList();
        }
        refreshLiveStatus();
        if (manual) {
          showToast(added > 0 ? \`已同步 \${added} 条新短信\` : '已是最新');
        }
      } catch (_) {
        state.consecutiveFailures += 1;
        refreshLiveStatus();
        if (manual) showToast('网络异常，请稍后重试');
      } finally {
        state.pollInFlight = false;
        if (manual) dom.btnRefresh.classList.remove('spinning');
      }
    }

    function syncToggleButtons() {
      dom.btnSound.classList.toggle('active', state.soundEnabled);
      dom.btnSound.textContent = state.soundEnabled ? '🔊 声音' : '🔇 静音';
      dom.btnAutoCopy.classList.toggle('active', state.autoCopyOtp);
      dom.btnNotify.classList.toggle('active', state.notifyEnabled);
    }

    // Boot & URL Parser
    async function boot() {
      const url = new URL(window.location.href);
      state.channel = url.searchParams.get('channel') || '';

      let hash = window.location.hash.substring(1).trim();
      if (hash.startsWith('key=')) hash = hash.substring(4);
      state.keyRaw = hash;

      if (!state.channel) {
        state.channel = 'ch_default';
      }
      dom.channelName.textContent = state.channel;
      syncToggleButtons();

      dom.channelChip.onclick = async () => {
        if (await copyText(window.location.href)) showToast('已复制完整接码链接');
      };

      const keyBytes = parseKeyBytes(state.keyRaw);
      if (keyBytes) {
        state.cryptoKey = await initCryptoKey(keyBytes);
        state.tokenHex = await sha256Hex(keyBytes);
        dom.secBanner.className = 'sec-banner';
        dom.secBannerText.textContent = '端到端零知识解密已激活 (AES-256-GCM)';
        await pollRecent(false);
        scheduleNextPoll();
        setInterval(refreshRelativeTimes, 15000);
      } else {
        dom.secBanner.className = 'sec-banner warn';
        dom.secBannerText.textContent = '尚未配置解密密钥，无法解密收到的验证码';
        refreshLiveStatus();
        dom.keyModal.classList.add('show');
      }

      // Event listeners
      dom.btnRefresh.onclick = () => pollRecent(true);

      dom.btnAutoCopy.onclick = () => {
        state.autoCopyOtp = !state.autoCopyOtp;
        savePrefs({ autoCopyOtp: state.autoCopyOtp });
        syncToggleButtons();
        showToast(state.autoCopyOtp ? '已开启新验证码自动复制' : '已关闭自动复制');
      };

      dom.btnSound.onclick = () => {
        state.soundEnabled = !state.soundEnabled;
        savePrefs({ soundEnabled: state.soundEnabled });
        syncToggleButtons();
      };

      dom.btnNotify.onclick = async () => {
        if (!('Notification' in window)) return alert('当前浏览器不支持桌面通知');
        if (state.notifyEnabled) {
          state.notifyEnabled = false;
          savePrefs({ notifyEnabled: false });
          syncToggleButtons();
          showToast('桌面提醒已关闭');
          return;
        }
        const perm = await Notification.requestPermission();
        if (perm === 'granted') {
          state.notifyEnabled = true;
          savePrefs({ notifyEnabled: true });
          syncToggleButtons();
          showToast('桌面提醒已开启');
        } else {
          state.notifyEnabled = false;
          savePrefs({ notifyEnabled: false });
          syncToggleButtons();
        }
      };

      dom.btnClearView.onclick = () => {
        const newestTs = state.items.length > 0 ? (state.items[0].timestamp || Date.now()) : Date.now();
        state.clearedBefore = newestTs;
        renderList();
        showToast('已清空当前视图（云端保留）');
      };

      dom.btnRestoreView.onclick = () => {
        state.clearedBefore = 0;
        renderList();
        showToast('已恢复全部历史记录');
      };

      dom.searchInput.addEventListener('input', () => {
        state.searchQuery = dom.searchInput.value;
        dom.btnSearchClear.classList.toggle('show', state.searchQuery.length > 0);
        renderList();
      });

      dom.btnSearchClear.onclick = () => {
        state.searchQuery = '';
        dom.searchInput.value = '';
        dom.btnSearchClear.classList.remove('show');
        renderList();
        dom.searchInput.focus();
      };

      dom.btnKey.onclick = dom.btnChangeKey.onclick = () => {
        dom.inputKey.value = state.keyRaw;
        dom.keyModal.classList.add('show');
      };
      dom.btnCancelModal.onclick = () => dom.keyModal.classList.remove('show');
      dom.btnSaveKey.onclick = async () => {
        const val = dom.inputKey.value.trim();
        const b = parseKeyBytes(val);
        if (!b) {
          alert('密钥格式不正确！请输入 64 位 Hex 字符串或 32 字节 Base64。');
          return;
        }
        window.location.hash = 'key=' + val;
        window.location.reload();
      };

      document.addEventListener('visibilitychange', () => {
        if (!document.hidden) {
          if (state.unreadCount > 0) {
            state.unreadCount = 0;
            state.latestOtp = '';
            updateDocumentTitle();
          }
          pollRecent(false);
        }
        scheduleNextPoll();
      });

      document.addEventListener('keydown', (e) => {
        const activeTag = document.activeElement ? document.activeElement.tagName : '';
        const typing = activeTag === 'INPUT' || activeTag === 'TEXTAREA';
        if (e.key === 'Escape') {
          if (dom.keyModal.classList.contains('show')) {
            dom.keyModal.classList.remove('show');
          } else if (state.searchQuery) {
            dom.btnSearchClear.click();
          }
          return;
        }
        if (typing) return;
        if (e.key === '/') {
          e.preventDefault();
          dom.searchInput.focus();
        } else if (e.key === 'r' || e.key === 'R') {
          e.preventDefault();
          pollRecent(true);
        }
      });
    }

    window.addEventListener('DOMContentLoaded', boot);
  </script>
</body>
</html>`;
}
