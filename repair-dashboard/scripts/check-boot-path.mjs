#!/usr/bin/env node
// Exercise the armed boot path the way a real machine does, with no hardware:
// sign in, arm every catalog profile in turn, fetch /boot.ipxe and each answer
// file with no cookie (iPXE and the installers send none), check them, then put
// the configuration back the way it was found.
//
//   node scripts/check-boot-path.mjs
//   BASE_URL=https://boot.innotel.tech ADMIN_TOKEN=... node scripts/check-boot-path.mjs
//
// It arms profiles while it runs: point it at a staging instance, never at the
// one a machine is installing from. Exits 1 when anything is broken.

import { createRequire } from 'node:module';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const require = createRequire(import.meta.url);
const catalog = require('../catalog.js');

const BASE = (process.env.BASE_URL || 'http://127.0.0.1:3000').replace(/\/+$/, '');
const HERE = path.dirname(fileURLToPath(import.meta.url));
const FALLBACK_KEY = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICheckBootPathPlaceholderKey repair@check';
const ANSWER_FILES = {
  ubuntu: ['user-data', 'meta-data'],
  debian: ['preseed.cfg'],
  rhel: ['ks.cfg'],
};

function adminToken() {
  if ((process.env.ADMIN_TOKEN || '').trim()) return process.env.ADMIN_TOKEN.trim();
  try {
    return fs.readFileSync(path.join(HERE, '..', 'data', 'admin-token'), 'utf8').trim();
  } catch (_) {
    return 'testtoken';
  }
}

const failures = [];
const skipped = [];
const fail = (where, message) => {
  failures.push(`${where}: ${message}`);
  console.log(`  FAIL ${message}`);
};
const ok = (message) => console.log(`  ok   ${message}`);
const skip = (message) => {
  skipped.push(message);
  console.log(`  skip ${message}`);
};

const artifacts = fs.mkdtempSync(path.join(os.tmpdir(), 'repair-bootpath-'));

async function login() {
  const res = await fetch(`${BASE}/login`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded', 'sec-fetch-site': 'same-origin' },
    body: new URLSearchParams({ token: adminToken() }),
    redirect: 'manual',
  });
  if (res.status !== 200) throw new Error(`sign-in failed (${res.status}); set ADMIN_TOKEN or data/admin-token`);
  return (res.headers.getSetCookie?.() || []).map((cookie) => cookie.split(';')[0]).join('; ');
}

function makeApi(cookie) {
  return async function api(body) {
    const res = await fetch(`${BASE}/api/state`, {
      method: 'POST',
      headers: { cookie, 'content-type': 'application/json', 'sec-fetch-site': 'same-origin' },
      body: JSON.stringify(body),
    });
    return { status: res.status, body: await res.json().catch(() => ({})) };
  };
}

function validator(name, args) {
  const which = spawnSync('sh', ['-c', `command -v ${name}`], { encoding: 'utf8' });
  if (which.status !== 0) return null;
  return spawnSync(name, args, { encoding: 'utf8' });
}

// A public origin behind TLS: the script has to hand the installer https URLs.
async function publicOriginScript(host) {
  return new Promise((resolve, reject) => {
    const target = new URL(BASE);
    const req = http.get(
      {
        host: target.hostname,
        port: target.port || 80,
        path: '/boot.ipxe',
        headers: { host, 'x-forwarded-host': host, 'x-forwarded-proto': 'https' },
      },
      (res) => {
        let body = '';
        res.on('data', (chunk) => (body += chunk));
        res.on('end', () => resolve(body));
      },
    );
    req.on('error', reject);
    req.setTimeout(15000, () => req.destroy(new Error('timed out')));
  });
}

const cookie = await login();
const api = makeApi(cookie);
const snapshot = (await (await fetch(`${BASE}/api/state`, { headers: { cookie } })).json()).config;
const keys = snapshot.sshKeys?.length ? snapshot.sshKeys : [FALLBACK_KEY];

// The installer and iPXE carry no admin cookie, so read exactly what they would.
async function fetchAsClient(url) {
  const res = await fetch(url, { headers: { 'user-agent': 'iPXE' } });
  return { status: res.status, type: res.headers.get('content-type') || '', body: await res.text() };
}

console.log(`boot path check · ${BASE}\n${catalog.list().length} profiles · artifacts in ${artifacts}\n`);

for (const profile of catalog.list()) {
  const id = profile.id;
  console.log(`=== ${id} (${profile.family})`);

  const armed = await api({ profile: id, mode: 'arm', sshKeys: keys });
  if (armed.status !== 200 || !armed.body.boot?.armed) {
    fail(id, `could not arm: ${armed.status} ${JSON.stringify(armed.body).slice(0, 160)}`);
    continue;
  }

  const boot = await fetchAsClient(`${BASE}/boot.ipxe`);
  fs.writeFileSync(path.join(artifacts, `${id}.boot.ipxe`), boot.body);
  const script = boot.body;

  if (boot.status !== 200) fail(id, `/boot.ipxe returned ${boot.status}`);
  if (!script.startsWith('#!ipxe\n')) fail(id, 'script does not start with a #!ipxe line');
  if (/\r/.test(script)) fail(id, 'script has CRLF line endings');
  const count = (pattern) => (script.match(pattern) || []).length;
  if (count(/^kernel /gm) !== 1) fail(id, `expected one kernel line, found ${count(/^kernel /gm)}`);
  if (count(/^initrd /gm) !== 1) fail(id, `expected one initrd line, found ${count(/^initrd /gm)}`);
  if (count(/^boot$/gm) !== 1) fail(id, 'missing the boot command');
  if (!/sanboot --no-describe --drive 0x80 \|\| exit 0/.test(script)) {
    fail(id, 'no local-disk fallback (a failed install would leave the machine stuck)');
  }
  const unresolved = script.replace(/\$\{ip\}/g, '').match(/\$\{[A-Za-z_]/);
  if (unresolved) fail(id, `unexpanded variable ${unresolved[0]} left in the script`);

  const kernelLine = (script.match(/^kernel (\S+) (.+)$/m) || []).slice(1);
  if (!kernelLine[0]) fail(id, 'kernel line has no URL');
  if (!/^https?:\/\//.test(kernelLine[0] || '')) fail(id, 'kernel URL is not absolute');
  if (!(kernelLine[1] || '').match(/\/answers\//)) fail(id, 'kernel line does not point the installer at the answer files');

  for (const file of ANSWER_FILES[profile.family] || []) {
    const url = `${BASE}/answers/${id}/${file}`;
    const answer = await fetchAsClient(url);
    fs.writeFileSync(path.join(artifacts, `${id}.${file}`), answer.body);
    if (answer.status !== 200) {
      fail(id, `${file} returned ${answer.status}`);
      continue;
    }
    if (!answer.type.startsWith('text/')) fail(id, `${file} served as ${answer.type}`);
    // meta-data is intentionally two lines; everything else is a full answer file.
    const minimum = file === 'meta-data' ? 24 : 200;
    if (answer.body.length < minimum) fail(id, `${file} is only ${answer.body.length} bytes`);
    if (/\r/.test(answer.body)) fail(id, `${file} has CRLF line endings`);
    // Template values look like ${hostname} or ${config.user}; shell parameter
    // expansion in a preseed command (${disk##*/}) carries an operator and is fine.
    if (/\$\{[A-Za-z_][A-Za-z0-9_.]*\}/.test(answer.body)) {
      fail(id, `${file} still has an unexpanded placeholder`);
    }
    // meta-data is only instance-id and local-hostname; the keys live in user-data.
    if (file !== 'meta-data') {
      for (const key of keys) {
        if (!answer.body.includes(key.trim())) fail(id, `${file} is missing an authorized SSH key`);
      }
    }
    if (file === 'user-data') {
      if (!answer.body.startsWith('#cloud-config')) fail(id, 'user-data does not start with #cloud-config');
      if (!/^autoinstall:$/m.test(answer.body)) fail(id, 'user-data has no autoinstall: section');
    }
    if (file === 'meta-data') {
      if (!/^instance-id: \S+/m.test(answer.body)) fail(id, 'meta-data has no instance-id');
      if (!/^local-hostname: \S+/m.test(answer.body)) fail(id, 'meta-data has no local-hostname');
    }
    if (file === 'preseed.cfg') {
      if (!/^d-i preseed\/late_command /m.test(answer.body)) fail(id, 'preseed has no late_command');
      if (!/^d-i mirror\/http\/hostname string \S+/m.test(answer.body)) fail(id, 'preseed has no mirror host');
      // Without this, a machine with two disks stops at partman's disk chooser.
      if (!/^d-i partman\/early_command string debconf-set partman-auto\/disk /m.test(answer.body)) {
        fail(id, 'preseed does not preselect the target disk (multi-disk machines would prompt)');
      }
      // Left unset, tasksel installs a desktop environment on a headless machine.
      if (!/^tasksel tasksel\/first multiselect .*\bstandard\b/m.test(answer.body)) {
        fail(id, 'preseed does not pin tasksel/first, so the desktop task may be installed');
      }
      // A preseed/url cannot set netcfg/*, so the name is written in late_command.
      if (!/^d-i preseed\/late_command string .*\/target\/etc\/hostname/m.test(answer.body)) {
        fail(id, 'preseed does not name the installed machine (late_command must write /etc/hostname)');
      }
    }
    if (file === 'ks.cfg') {
      if (!/^%packages$/m.test(answer.body) || !/^%end$/m.test(answer.body)) fail(id, 'kickstart has no %packages block');
      const environment = (answer.body.match(/^@\^(\S+)$/m) || [])[1];
      if (!environment) fail(id, 'kickstart selects no comps environment');
      else if (profile.environment && environment !== profile.environment) {
        fail(id, `kickstart asks for @^${environment}, profile declares @^${profile.environment}`);
      }
      const check = validator('ksvalidator', [path.join(artifacts, `${id}.${file}`)]);
      if (check) {
        if (check.status === 0) ok('ksvalidator accepts the kickstart');
        else fail(id, `ksvalidator rejected the kickstart: ${(check.stderr || check.stdout).trim().split('\n')[0]}`);
      } else {
        skip(`${id}: ksvalidator not installed, kickstart only checked for structure`);
      }
    }
    if (file === 'preseed.cfg') {
      const check = validator('debconf-set-selections', ['-c', path.join(artifacts, `${id}.${file}`)]);
      if (check) {
        if (check.status === 0) ok('debconf accepts the preseed');
        else fail(id, `debconf rejected the preseed: ${(check.stderr || check.stdout).trim()}`);
      } else {
        skip(`${id}: debconf-set-selections not installed, preseed only checked for structure`);
      }
    }
    ok(`answers/${file} ${answer.status} ${answer.type} ${answer.body.length}B`);
  }
  ok(`boot.ipxe ${boot.status}, ${script.split('\n').length} lines`);
}

console.log('\n=== public origin behind TLS');
const publicHost = process.env.PUBLIC_HOST || (snapshot.baseUrl ? new URL(snapshot.baseUrl).host : '');
if (publicHost) {
  const script = await publicOriginScript(publicHost);
  if (script.includes(`https://${publicHost}/answers/`)) ok(`script points answers at https://${publicHost}`);
  else fail('public', `script does not use https://${publicHost}/answers/ behind the proxy`);
  // Machines fetch /boot.ipxe over plain http from the pxe name, and the
  // installer's answers have to stay on https regardless.
  const plain = await fetchAsClient(`${BASE}/boot.ipxe`);
  if (!/^kernel /m.test(plain.body)) {
    skip('plain http boot: nothing was armed at that moment');
  } else if (plain.body.includes(`http://${publicHost}/answers/`)) {
    fail('public', 'a plain http boot handed the installer http answer URLs');
  } else if (plain.body.includes(`https://${publicHost}/answers/`)) {
    ok(`plain http boot still points answers at https://${publicHost}`);
  } else {
    fail('public', 'a plain http boot points the answers at neither origin');
  }
} else {
  console.log('  skip set PUBLIC_HOST (or a base URL in the panel) to check the proxy-rendered URLs');
}

console.log('\n=== safety when nothing is armed');
await api({ mode: 'disarm', sshKeys: keys });
const idle = await fetchAsClient(`${BASE}/boot.ipxe`);
fs.writeFileSync(path.join(artifacts, 'idle.boot.ipxe'), idle.body);
if (/^kernel /m.test(idle.body)) fail('safety', 'a disarmed server still hands out a kernel line');
else ok('disarmed /boot.ipxe boots the local disk');
const denied = await fetchAsClient(`${BASE}/answers/${catalog.list()[0].id}/user-data`);
if (denied.status !== 404) fail('safety', `disarmed answer files returned ${denied.status}`);
else ok('disarmed answer files are 404');

// Put the admin's own settings back.
const restore = await api({
  profile: snapshot.profile || '',
  sshKeys: snapshot.sshKeys || [],
  hostnamePrefix: snapshot.hostnamePrefix,
  adminUser: snapshot.adminUser,
  timezone: snapshot.timezone,
  locale: snapshot.locale,
  layout: snapshot.layout,
  extraKernelArgs: snapshot.extraKernelArgs,
  baseUrl: snapshot.baseUrl,
  armMinutes: snapshot.armMinutes,
  mode: snapshot.armed ? 'arm' : 'disarm',
});
if (restore.status !== 200) fail('restore', `could not restore the previous config (${restore.status})`);
else ok('previous config restored');

if (skipped.length) {
  console.log(`\nNOT VERIFIED: ${skipped.length} answer file(s) passed only the structural checks`);
  for (const line of skipped) console.log(` - ${line}`);
  console.log('   install the missing validator to have them parsed properly');
}

console.log(`\n${failures.length ? `FAILED: ${failures.length} finding(s)` : 'PASS: every profile served a usable boot path'}`);
for (const line of failures) console.log(` - ${line}`);
process.exit(failures.length ? 1 : 0);
