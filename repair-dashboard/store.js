'use strict';

const fs = require('node:fs');
const path = require('node:path');

const DATA_DIR = process.env.DATA_DIR || path.join(__dirname, 'data');
const CONFIG_PATH = path.join(DATA_DIR, 'config.json');
const LOG_PATH = path.join(DATA_DIR, 'boot-events.ndjson');
const MAX_EVENTS = 500;
const MAX_LOG_LINES = 2000;

let config = defaults();
let events = [];
let logLines = 0;

function defaults() {
  return {
    profile: null,
    armed: false,
    armedUntil: null,
    armMinutes: 60,
    baseUrl: '',
    hostnamePrefix: 'repair',
    adminUser: 'repair',
    sshKeys: [],
    timezone: 'UTC',
    locale: 'en_US.UTF-8',
    layout: 'direct',
    extraKernelArgs: '',
    overrides: {},
    revision: 0,
    updatedAt: null,
  };
}

function sanitizeLoaded(input) {
  const next = Object.assign(defaults(), input);
  if (!Array.isArray(next.sshKeys)) next.sshKeys = [];
  next.sshKeys = next.sshKeys.filter((key) => typeof key === 'string');
  if (typeof next.overrides !== 'object' || next.overrides === null || Array.isArray(next.overrides)) next.overrides = {};
  if (!Number.isInteger(next.revision) || next.revision < 0) next.revision = 0;
  if (next.armed && next.armedUntil && Date.now() >= next.armedUntil) {
    next.armed = false;
    next.armedUntil = null;
  }
  return next;
}

function init() {
  fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 });
  try {
    config = sanitizeLoaded(JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')));
  } catch (error) {
    if (error.code !== 'ENOENT') console.error('[network-repair] config read failed:', error.message);
  }
  try {
    const lines = fs.readFileSync(LOG_PATH, 'utf8').split('\n').filter(Boolean);
    logLines = lines.length;
    events = lines
      .slice(-MAX_EVENTS)
      .map((line) => {
        try {
          return JSON.parse(line);
        } catch (_) {
          return null;
        }
      })
      .filter(Boolean)
      .reverse();
  } catch (error) {
    if (error.code !== 'ENOENT') console.error('[network-repair] boot log read failed:', error.message);
  }
}

function get() {
  return config;
}

function replace(next) {
  config = Object.assign(defaults(), next, {
    revision: (config.revision || 0) + 1,
    updatedAt: new Date().toISOString(),
  });
  const temp = `${CONFIG_PATH}.tmp`;
  fs.writeFileSync(temp, `${JSON.stringify(config, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(temp, CONFIG_PATH);
}

function logEvent(input) {
  const event = {
    at: new Date().toISOString(),
    stage: String(input.stage || '').slice(0, 16),
    profile: String(input.profile || '').slice(0, 64),
    hostname: String(input.hostname || '').slice(0, 63),
    ip: String(input.ip || '').slice(0, 64),
    detail: String(input.detail || '').slice(0, 120),
    ua: String(input.ua || '').slice(0, 180),
  };
  events.unshift(event);
  if (events.length > MAX_EVENTS) events.length = MAX_EVENTS;
  try {
    fs.appendFileSync(LOG_PATH, `${JSON.stringify(event)}\n`);
    logLines += 1;
    if (logLines > MAX_LOG_LINES) trimLog();
  } catch (error) {
    console.error('[network-repair] boot log write failed:', error.message);
  }
}

function trimLog() {
  const kept = events
    .slice(0, MAX_EVENTS)
    .reverse()
    .map((event) => JSON.stringify(event))
    .join('\n');
  fs.writeFileSync(LOG_PATH, `${kept}\n`);
  logLines = MAX_EVENTS;
}

function recent(limit) {
  return events.slice(0, Number(limit) || 100);
}

module.exports = { init, get, replace, logEvent, recent, defaults, dataDir: DATA_DIR };
