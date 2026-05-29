#!/usr/bin/env node
// deepseek-proxy — minimal, fast Claude Code <-> DeepSeek compatibility shim.
//
// Why: Claude Code with an opus model sends adaptive thinking, which makes it
// emit auxiliary context (SessionStart hook output, the skills list, ...) as
// standalone role:"system" messages inside messages[]. DeepSeek's /anthropic
// shim only accepts user/assistant there and 400s. This proxy rewrites only the
// REQUEST: any non-user/assistant message is folded into the top-level `system`
// field, consecutive same-role messages are merged, a leading assistant turn is
// dropped. The RESPONSE is streamed straight through untouched (SSE-safe), so it
// adds no perceptible latency. Connections to DeepSeek are kept alive.
//
// Run:  node ~/.claude/deepseek-proxy.mjs        (listens 127.0.0.1:8787)
// Point Claude Code at it:  ANTHROPIC_BASE_URL=http://127.0.0.1:8787

import http from 'node:http';
import https from 'node:https';

const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const UPSTREAM_HOST = 'api.deepseek.com';
const UPSTREAM_BASE = '/anthropic';
const DEBUG = process.env.PROXY_DEBUG === '1';

// Reuse TLS connections to DeepSeek — avoids a handshake per turn.
const agent = new https.Agent({ keepAlive: true, maxSockets: 16 });

const log = (...a) => { if (DEBUG) console.error('[proxy]', ...a); };

function textOf(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) {
    return content
      .filter((b) => b && typeof b.text === 'string')
      .map((b) => b.text)
      .join('\n');
  }
  return '';
}

const asBlocks = (c) =>
  Array.isArray(c) ? c : typeof c === 'string' ? [{ type: 'text', text: c }] : [];

function sanitize(body) {
  if (!body || !Array.isArray(body.messages)) return body;

  const sysExtra = [];
  const kept = [];
  for (const m of body.messages) {
    if (!m || typeof m !== 'object') continue;
    if (m.role !== 'user' && m.role !== 'assistant') {
      const t = textOf(m.content);
      if (t.trim()) sysExtra.push(t);
      continue;
    }
    kept.push(m);
  }

  // Fold the stray system-role text into the top-level system field. Append so
  // the early prefix stays stable across turns (helps DeepSeek's auto-cache).
  if (sysExtra.length) {
    const extra = sysExtra.join('\n\n');
    if (Array.isArray(body.system)) {
      body.system = [...body.system, { type: 'text', text: extra }];
    } else if (typeof body.system === 'string') {
      body.system = body.system + '\n\n' + extra;
    } else {
      body.system = extra;
    }
  }

  // Drop leading assistant turn so history starts on user.
  while (kept.length && kept[0].role === 'assistant') kept.shift();

  // Merge consecutive same-role messages.
  const merged = [];
  for (const m of kept) {
    const last = merged[merged.length - 1];
    if (last && last.role === m.role) {
      last.content = [...asBlocks(last.content), ...asBlocks(m.content)];
    } else {
      merged.push(m);
    }
  }
  body.messages = merged;
  return body;
}

const server = http.createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    const raw = Buffer.concat(chunks);
    let out = raw;
    if (req.method === 'POST' && raw.length) {
      try {
        out = Buffer.from(JSON.stringify(sanitize(JSON.parse(raw.toString('utf8')))), 'utf8');
      } catch (e) {
        log('passthrough non-JSON:', e.message);
      }
    }

    let path = req.url || '/';
    if (path.startsWith(UPSTREAM_BASE)) path = path.slice(UPSTREAM_BASE.length);
    if (!path.startsWith('/')) path = '/' + path;

    const headers = { ...req.headers, host: UPSTREAM_HOST };
    headers['content-length'] = Buffer.byteLength(out);
    delete headers['accept-encoding']; // keep SSE plain so it streams cleanly

    const up = https.request(
      { host: UPSTREAM_HOST, port: 443, method: req.method, path: UPSTREAM_BASE + path, headers, agent },
      (ur) => {
        res.writeHead(ur.statusCode || 502, ur.headers);
        ur.pipe(res); // stream straight through — token-by-token, no buffering
      }
    );
    up.on('error', (e) => {
      log('upstream error:', e.message);
      if (!res.headersSent) res.writeHead(502, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { type: 'proxy_error', message: e.message } }));
    });
    up.end(out);
  });
});

server.listen(PORT, HOST, () =>
  console.error(`deepseek-proxy on http://${HOST}:${PORT} -> https://${UPSTREAM_HOST}${UPSTREAM_BASE}`)
);
