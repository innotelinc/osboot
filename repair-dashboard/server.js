'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const catalog = require('./catalog');
const render = require('./render');
const store = require('./store');

const PORT = Number(process.env.PORT || 3000);
const HOST = process.env.HOST || '0.0.0.0';
const SESSION_COOKIE = 'repair_session';
const TOKEN_FILE = path.join(store.dataDir, 'admin-token');

let generatedToken = '';
const ADMIN_TOKEN = resolveAdminToken();

function resolveAdminToken() {
  const configured = (process.env.ADMIN_TOKEN || '').trim();
  if (configured) return configured;
  let stored = '';
  try {
    stored = fs.readFileSync(TOKEN_FILE, 'utf8').trim();
  } catch (_) {
    stored = '';
  }
  if (/^[A-Za-z0-9._-]{16,}$/.test(stored)) return stored;
  const token = crypto.randomBytes(24).toString('hex');
  try {
    fs.mkdirSync(store.dataDir, { recursive: true, mode: 0o700 });
    fs.writeFileSync(TOKEN_FILE, `${token}\n`, { mode: 0o600 });
    generatedToken = token;
  } catch (error) {
    console.error('[network-repair] could not save the admin token:', error.message);
  }
  return token;
}
const SESSION_SECONDS = 12 * 60 * 60;
const ASSET_DIR = path.join(__dirname, 'assets');
const ADMIN_HTML = fs.readFileSync(path.join(__dirname, 'admin.html'), 'utf8');
const LOGIN_ATTEMPTS = new Map();

const URL_PATTERN = /^https?:\/\/[^\s'"<>]+$/;
const KEY_PATTERN =
  /^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp\d+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/]+={0,2}( [^\r\n]{0,120})?$/;

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function send(res, status, type, body, extra) {
  const payload = Buffer.isBuffer(body) ? body : Buffer.from(String(body));
  res.writeHead(
    status,
    Object.assign(
      {
        'content-type': type,
        'content-length': payload.length,
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'referrer-policy': 'no-referrer',
      },
      extra || {},
    ),
  );
  res.end(payload);
}

function json(res, status, value) {
  send(res, status, 'application/json; charset=utf-8', JSON.stringify(value));
}

function escapeHtml(value) {
  return String(value == null ? '' : value).replace(/[&<>"']/g, (character) => {
    switch (character) {
      case '&':
        return '&amp;';
      case '<':
        return '&lt;';
      case '>':
        return '&gt;';
      case '"':
        return '&quot;';
      default:
        return '&#39;';
    }
  });
}

function loginPage(message) {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>network repair · sign in</title>
<style>
:root { color-scheme: dark; }
body { margin:0; min-height:100vh; display:grid; place-items:center; background:#0b0f14; color:#d7e2ea; font:14px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace; }
main { width:min(420px,90vw); padding:28px; border:1px solid #1e2b36; border-radius:14px; background:#111820; }
h1 { margin:0 0 6px; font-size:18px; letter-spacing:.02em; }
p { margin:0 0 18px; color:#7d8fa0; }
label { display:block; font-size:12px; color:#7d8fa0; margin-bottom:6px; }
input { width:100%; padding:11px 12px; border-radius:9px; border:1px solid #263642; background:#0b0f14; color:#d7e2ea; font:inherit; }
button { margin-top:14px; width:100%; padding:11px 12px; border:0; border-radius:9px; background:#3ddc97; color:#04140c; font:inherit; font-weight:700; cursor:pointer; }
.error { margin-top:14px; color:#ff6b6b; }
</style>
</head>
<body>
<main>
  <h1>network repair</h1>
  <p>admin panel · enter the deploy token (ADMIN_TOKEN, or data/admin-token on the server)</p>
  <form method="post" action="/login" autocomplete="off">
    <label for="token">admin token</label>
    <input id="token" name="token" type="password" autofocus spellcheck="false">
    <button type="submit">sign in</button>
  </form>
  ${message ? `<p class="error">${escapeHtml(message)}</p>` : ''}
</main>
</body>
</html>
`;
}

function sessionToken() {
  return crypto.createHmac('sha256', ADMIN_TOKEN).update('repair-dashboard/session/v1').digest('hex');
}

function readSession(req) {
  for (const part of String(req.headers.cookie || '').split(';')) {
    const trimmed = part.trim();
    if (trimmed.startsWith(`${SESSION_COOKIE}=`)) return decodeURIComponent(trimmed.slice(SESSION_COOKIE.length + 1));
  }
  return '';
}

function isSecure(req) {
  if (req.socket && req.socket.encrypted) return true;
  return String(req.headers['x-forwarded-proto'] || '').split(',')[0].trim().toLowerCase() === 'https';
}

function readBearer(req) {
  const header = String(req.headers.authorization || '');
  if (!/^bearer\s+/i.test(header)) return '';
  return header.replace(/^bearer\s+/i, '').trim();
}

function isAdmin(req) {
  if (!ADMIN_TOKEN) return false;
  const expected = Buffer.from(sessionToken());
  for (const candidate of [readSession(req), readBearer(req)]) {
    if (!candidate) continue;
    const given = Buffer.from(candidate);
    if (given.length !== expected.length) continue;
    if (crypto.timingSafeEqual(given, expected)) return true;
  }
  return false;
}

function sessionCookie(req, value, maxAge) {
  const secure = isSecure(req);
  return [
    `${SESSION_COOKIE}=${encodeURIComponent(value)}`,
    'Path=/',
    'HttpOnly',
    `SameSite=${secure ? 'None' : 'Lax'}`,
    secure ? 'Secure' : '',
    `Max-Age=${maxAge}`,
  ]
    .filter(Boolean)
    .join('; ');
}

function panelPage(token) {
  const bootstrap = [
    '<script>',
    `try{sessionStorage.setItem(${JSON.stringify(SESSION_COOKIE)},${JSON.stringify(token)})}catch(_){}`,
    'try{history.replaceState(null,"","/")}catch(_){}',
    '</script>',
  ].join('');
  return ADMIN_HTML.split('<body>').join(`<body>\n${bootstrap}`);
}

function readBody(req, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        reject(new HttpError(413, 'request body too large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

// Behind Coolify, a reverse proxy or a preview tunnel the proxy can rewrite Host,
// so the browser's Sec-Fetch-Site header is the reliable same-origin signal.
// Fall back to comparing Origin with the request hosts for older clients.
function sameOrigin(req) {
  const site = String(req.headers['sec-fetch-site'] || '').trim().toLowerCase();
  if (site === 'same-origin' || site === 'none') return true;
  if (site === 'same-site' || site === 'cross-site') return false;
  const origin = req.headers.origin;
  if (!origin) return true;
  let host;
  try {
    host = new URL(origin).host;
  } catch (_) {
    return false;
  }
  const candidates = String(req.headers['x-forwarded-host'] || '')
    .split(',')
    .map((value) => value.trim())
    .filter(Boolean)
    .concat([String(req.headers.host || '')]);
  return candidates.includes(host);
}

function clientOf(req) {
  const forwarded = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
  const address = forwarded || String(req.socket.remoteAddress || '');
  return {
    ip: address.replace(/^::ffff:/, ''),
    ua: String(req.headers['user-agent'] || '').slice(0, 180),
  };
}

function baseUrlFor(req) {
  const configured = store.get().baseUrl;
  if (configured) return configured;
  const proto = String(req.headers['x-forwarded-proto'] || 'http').split(',')[0].trim() || 'http';
  const host = String(req.headers['x-forwarded-host'] || req.headers.host || `localhost:${PORT}`)
    .split(',')[0]
    .trim();
  return `${proto}://${host}`;
}

/**
 * Base URL for the installer's answer files.
 *
 * Machines fetch /boot.ipxe over plain http from an internal name, but the
 * installer should pull its answers over https: it has a real certificate store
 * and the answers describe the whole install. PUBLIC_HOST (or a base URL set in
 * the panel) is that public origin; without one, fall back to the request.
 */
function answerBaseFor(req) {
  const configured = store.get().baseUrl;
  if (configured) return configured;
  const publicHost = (process.env.PUBLIC_HOST || '').trim().replace(/\/+$/, '');
  if (publicHost) return /^https?:\/\//.test(publicHost) ? publicHost : `https://${publicHost}`;
  return baseUrlFor(req);
}

function gate() {
  const config = store.get();
  const profile = config.profile ? catalog.findProfile(config.profile) : null;
  if (!profile) return { armed: false, reason: 'no OS selected by the admin', profile: null, config };
  if (!config.armed) return { armed: false, reason: 'repair profile is disarmed', profile, config };
  if (config.armedUntil && Date.now() >= config.armedUntil) {
    return { armed: false, reason: 'arm window expired', profile, config };
  }
  return { armed: true, reason: '', profile, config };
}

function bootState(state) {
  return {
    armed: state.armed,
    reason: state.reason,
    profile: state.profile ? state.profile.id : '',
    armedUntil: state.armedUntil || null,
  };
}

function allowLogin(ip) {
  const now = Date.now();
  const entry = LOGIN_ATTEMPTS.get(ip);
  if (!entry || now > entry.reset) {
    LOGIN_ATTEMPTS.set(ip, { count: 0, reset: now + 10 * 60 * 1000 });
    return true;
  }
  return entry.count < 8;
}

function recordFailure(ip) {
  const entry = LOGIN_ATTEMPTS.get(ip);
  if (entry) entry.count += 1;
}

function textField(value, label, max, pattern) {
  const raw = value === undefined || value === null ? '' : String(value).trim();
  if (raw.length > max) throw new HttpError(400, `${label} is too long`);
  if (pattern && raw && !pattern.test(raw)) throw new HttpError(400, `${label} is not valid`);
  return raw;
}

function parseKeys(input) {
  if (Array.isArray(input)) return input.map((key) => String(key));
  const keys = String(input || '')
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line && !line.startsWith('#'));
  if (keys.length > 10) throw new HttpError(400, 'use at most 10 SSH public keys');
  for (const key of keys) {
    if (!KEY_PATTERN.test(key)) throw new HttpError(400, `not an SSH public key: ${key.slice(0, 40)}`);
  }
  return keys;
}

function buildConfig(input, current) {
  const next = Object.assign({}, current);

  if (input.profile !== undefined) {
    const wanted = String(input.profile || '');
    if (!wanted) next.profile = null;
    else if (catalog.findProfile(wanted)) next.profile = wanted;
    else throw new HttpError(400, 'unknown OS profile');
  }

  if (input.hostnamePrefix !== undefined) {
    next.hostnamePrefix =
      textField(input.hostnamePrefix, 'hostname prefix', 31, /^[A-Za-z0-9][A-Za-z0-9-]*$/).toLowerCase() || 'repair';
  }
  if (input.adminUser !== undefined) {
    next.adminUser = textField(input.adminUser, 'admin user', 32, /^[a-z_][a-z0-9_-]*$/) || 'repair';
  }
  if (input.sshKeys !== undefined) next.sshKeys = parseKeys(input.sshKeys);
  if (input.timezone !== undefined) {
    next.timezone = textField(input.timezone, 'timezone', 64, /^[A-Za-z0-9_+\-/]+$/) || 'UTC';
  }
  if (input.locale !== undefined) {
    next.locale = textField(input.locale, 'locale', 32, /^[A-Za-z0-9_.@-]+$/) || 'en_US.UTF-8';
  }
  if (input.layout !== undefined) {
    const layout = String(input.layout || '');
    if (layout !== 'direct' && layout !== 'lvm') throw new HttpError(400, 'layout must be direct or lvm');
    next.layout = layout;
  }
  if (input.extraKernelArgs !== undefined) {
    next.extraKernelArgs =
      textField(input.extraKernelArgs, 'extra kernel arguments', 400, /^[A-Za-z0-9_=.:/,\- ]*$/).replace(/\s+/g, ' ');
  }
  if (input.baseUrl !== undefined) {
    const base = textField(input.baseUrl, 'public base URL', 200, URL_PATTERN).replace(/\/+$/, '');
    next.baseUrl = base;
  }
  if (input.armMinutes !== undefined) {
    const minutes = Number(input.armMinutes);
    if (!Number.isInteger(minutes) || minutes < 0 || minutes > 10080) {
      throw new HttpError(400, 'arm window must be between 0 and 10080 minutes');
    }
    next.armMinutes = minutes;
  }

  if (input.override !== undefined && typeof input.override === 'object') {
    const target = next.profile;
    if (target) {
      const clean = {};
      for (const field of ['kernel', 'initrd', 'iso', 'repo', 'mirror']) {
        const value = textField(input.override[field], `${field} override`, 400, URL_PATTERN).replace(/\/+$/, '');
        clean[field] = value;
      }
      next.overrides = Object.assign({}, next.overrides, { [target]: clean });
    }
  }

  const mode = input.mode === 'arm' || input.mode === 'disarm' ? input.mode : 'save';
  if (mode === 'disarm') {
    next.armed = false;
    next.armedUntil = null;
  } else if (mode === 'arm') {
    if (!next.profile) throw new HttpError(400, 'select an OS before arming');
    if (!next.sshKeys.length) throw new HttpError(400, 'add at least one SSH public key before arming');
    next.armed = true;
    next.armedUntil = next.armMinutes > 0 ? Date.now() + next.armMinutes * 60000 : null;
  }

  return next;
}

function statePayload() {
  const state = gate();
  return {
    config: store.get(),
    profiles: catalog.list(),
    boot: Object.assign(bootState(state), { armedUntil: store.get().armedUntil }),
    events: store.recent(100),
  };
}

async function handle(req, res) {
  const url = new URL(String(req.url || '/'), `http://${req.headers.host || 'localhost'}`);
  let pathname;
  try {
    pathname = decodeURIComponent(url.pathname);
  } catch (_) {
    throw new HttpError(400, 'malformed path');
  }
  const method = req.method || 'GET';

  if (method === 'GET' && pathname === '/healthz') {
    return send(res, 200, 'text/plain; charset=utf-8', 'ok\n');
  }

  if (method === 'GET' && pathname === '/boot.ipxe') {
    const state = gate();
    const client = clientOf(req);
    const hostname = render.hostnameFor(state.config, client);
    const script = state.armed
      ? render.bootScript(state.profile, state.config, answerBaseFor(req), hostname)
      : render.idleScript(state.reason);
    store.logEvent({
      stage: state.armed ? 'boot' : 'idle',
      profile: state.profile ? state.profile.id : '',
      hostname: state.armed ? hostname : '',
      ip: client.ip,
      detail: state.armed ? 'iPXE boot script served' : state.reason,
      ua: client.ua,
    });
    return send(res, 200, 'text/plain; charset=utf-8', script);
  }

  if (method === 'GET' && pathname === '/menu.ipxe') {
    const script = [
      '#!ipxe',
      '',
      '# network repair: the menu is disabled, boot straight into the armed OS',
      `chain --autofree ${baseUrlFor(req)}/boot.ipxe || exit 0`,
      '',
    ].join('\n');
    return send(res, 200, 'text/plain; charset=utf-8', script);
  }

  if (method === 'GET' && (pathname === '/ipxe.efi' || pathname === '/netboot.xyz-snp.efi')) {
    const file = path.join(ASSET_DIR, 'ipxe.efi');
    let stat = null;
    try {
      stat = fs.statSync(file);
    } catch (_) {
      stat = null;
    }
    if (!stat || !stat.isFile()) {
      return send(
        res,
        404,
        'text/plain; charset=utf-8',
        'ipxe.efi is not installed: copy the bootloader you built to assets/ipxe.efi\n',
      );
    }
    res.writeHead(200, {
      'content-type': 'application/octet-stream',
      'content-length': stat.size,
      'cache-control': 'public, max-age=300',
      'x-content-type-options': 'nosniff',
    });
    fs.createReadStream(file).pipe(res);
    return undefined;
  }

  if (method === 'GET' && pathname.startsWith('/answers/')) {
    const segments = pathname.split('/');
    const profileId = segments[2] || '';
    const fileName = segments.slice(3).join('/');
    const state = gate();
    const profile = catalog.findProfile(profileId);
    if (!state.armed || !profile || state.profile.id !== profileId) {
      return send(res, 404, 'text/plain; charset=utf-8', 'no repair profile is armed for this target\n');
    }
    const client = clientOf(req);
    const hostname = render.hostnameFor(state.config, client);
    const answer = render.answerFiles(profile, state.config, hostname).find((entry) => entry.name === fileName);
    if (!answer) return send(res, 404, 'text/plain; charset=utf-8', 'unknown answer file\n');
    store.logEvent({
      stage: 'answers',
      profile: profile.id,
      hostname,
      ip: client.ip,
      detail: answer.name,
      ua: client.ua,
    });
    return send(res, 200, answer.type, answer.body);
  }

  if (method === 'POST' && pathname === '/login') {
    if (!sameOrigin(req)) return send(res, 403, 'text/plain; charset=utf-8', 'cross-origin login refused\n');
    const ip = clientOf(req).ip;
    if (!allowLogin(ip)) return send(res, 429, 'text/plain; charset=utf-8', 'too many attempts, wait ten minutes\n');
    const form = new URLSearchParams(await readBody(req, 8 * 1024));
    const token = String(form.get('token') || '').trim();
    const expected = ADMIN_TOKEN;
    const matches =
      token.length === expected.length && crypto.timingSafeEqual(Buffer.from(token), Buffer.from(expected));
    if (!matches) {
      recordFailure(ip);
      return send(res, 401, 'text/html; charset=utf-8', loginPage('token rejected'));
    }
    const session = sessionToken();
    const page = panelPage(session);
    res.writeHead(200, {
      'content-type': 'text/html; charset=utf-8',
      'content-length': Buffer.byteLength(page),
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
      'referrer-policy': 'no-referrer',
      'set-cookie': sessionCookie(req, session, SESSION_SECONDS),
    });
    return res.end(page);
  }

  if (method === 'POST' && pathname === '/logout') {
    res.writeHead(303, {
      location: '/',
      'set-cookie': sessionCookie(req, '', 0),
      'cache-control': 'no-store',
    });
    return res.end();
  }

  if (pathname === '/') {
    if (!isAdmin(req)) return send(res, 200, 'text/html; charset=utf-8', loginPage(''));
    return send(res, 200, 'text/html; charset=utf-8', ADMIN_HTML);
  }

  if (pathname === '/api/state') {
    if (!isAdmin(req)) return json(res, 401, { error: 'admin session required' });
    if (method === 'GET') return json(res, 200, statePayload());
    if (method === 'POST') {
      if (!sameOrigin(req)) return json(res, 403, { error: 'cross-origin request refused' });
      let input;
      try {
        input = JSON.parse((await readBody(req)) || '{}');
      } catch (error) {
        if (error instanceof HttpError) throw error;
        throw new HttpError(400, 'body must be JSON');
      }
      store.replace(buildConfig(input, store.get()));
      return json(res, 200, statePayload());
    }
    return json(res, 405, { error: 'method not allowed' });
  }

  if (pathname === '/api/events' && method === 'GET') {
    if (!isAdmin(req)) return json(res, 401, { error: 'admin session required' });
    const state = gate();
    return json(res, 200, { events: store.recent(100), boot: bootState(state) });
  }

  return send(res, 404, 'text/plain; charset=utf-8', 'not found\n');
}

store.init();

const server = http.createServer((req, res) => {
  handle(req, res).catch((error) => {
    const status = error instanceof HttpError ? error.status : 500;
    if (status >= 500) console.error('[network-repair]', error);
    if (res.headersSent) {
      res.end();
      return;
    }
    send(res, status, 'application/json; charset=utf-8', JSON.stringify({ error: error.message }));
  });
});

server.listen(PORT, HOST, () => {
  console.log(`[network-repair] listening on http://${HOST}:${PORT}`);
  console.log(`[network-repair] ${catalog.list().length} OS profiles`);
  if ((process.env.ADMIN_TOKEN || '').trim()) {
    console.log('[network-repair] admin token from ADMIN_TOKEN');
  } else if (generatedToken) {
    console.log(`[network-repair] admin token ${generatedToken}`);
    console.log(`[network-repair] token saved to ${TOKEN_FILE} (read it there on later starts)`);
  } else {
    console.log(`[network-repair] admin token read from ${TOKEN_FILE}`);
  }
  console.log(`[network-repair] state in ${store.dataDir}`);
});

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
