'use strict';

// Локальный HTTP-сервис для связи колонки YaJarvis с OpenCode на ПК.
// Слушает LAN, проверяет токен и подсеть, запускает `opencode run` в отдельной рабочей папке.

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn } = require('child_process');

const ROOT = __dirname;
const CONFIG_PATH = path.join(ROOT, 'config.json');
const LOG_DIR = path.join(ROOT, 'logs');
const LOG_PATH = path.join(LOG_DIR, 'opencode.log');
const PID_PATH = path.join(ROOT, 'server.pid');

function clampInt(value, min, max, fallback) {
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.floor(n)));
}

function loadConfig() {
  const raw = fs.readFileSync(CONFIG_PATH, 'utf8').replace(/^\uFEFF/, '');
  const c = JSON.parse(raw);
  return {
    port: clampInt(c.port, 1, 65535, 8766),
    token: String(c.token || ''),
    allowCidr: String(c.allowCidr || '192.168.0.0/24'),
    opencodePath: String(c.opencodePath || '').trim(),
    workspace: String(c.workspace || '').trim() || path.join(ROOT, 'workspace'),
    model: String(c.model || '').trim(),
    agent: String(c.agent || '').trim(),
    autoApprove: c.autoApprove === true,
    timeoutSec: clampInt(c.timeoutSec, 10, 900, 180),
    maxAnswerChars: clampInt(c.maxAnswerChars, 200, 20000, 4000),
    continueSession: c.continueSession !== false,
    title: String(c.title || 'YaJarvis голос').trim() || 'YaJarvis голос',
  };
}

let config = loadConfig();
try {
  fs.mkdirSync(config.workspace, { recursive: true });
} catch (_) {
  // папку создаст сам OpenCode при первом запуске
}

let currentJob = null;
let lastResult = null;
// При continueSession=true первый запрос после /reset идёт без --continue (новый чат),
// а все следующие — с --continue (продолжение этого же чата).
let continueNext = config.continueSession;

function log(...args) {
  try {
    fs.mkdirSync(LOG_DIR, { recursive: true });
    const line = `${new Date().toISOString()} ${args.join(' ')}\n`;
    fs.appendFileSync(LOG_PATH, line, 'utf8');
  } catch (_) {
    // логирование не должно ронять сервис
  }
}

function ipToInt(ip) {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(ip);
  if (!m) return null;
  const parts = m.slice(1).map(Number);
  if (parts.some((n) => n < 0 || n > 255)) return null;
  return ((parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]) >>> 0;
}

function normalizeIp(addr) {
  if (!addr) return '';
  if (addr.startsWith('::ffff:')) return addr.slice(7);
  return addr;
}

function inCidr(ip, cidr) {
  const [base, bitsRaw] = String(cidr).split('/');
  const bits = Number(bitsRaw);
  const ipInt = ipToInt(ip);
  const baseInt = ipToInt(base);
  if (ipInt === null || baseInt === null || !Number.isInteger(bits) || bits < 0 || bits > 32) return false;
  if (bits === 0) return true;
  const mask = (0xffffffff << (32 - bits)) >>> 0;
  return (ipInt & mask) === (baseInt & mask);
}

function isAllowed(ip) {
  if (ip === '127.0.0.1' || ip === '::1') return true;
  return inCidr(ip, config.allowCidr);
}

function tokenOk(header) {
  if (!config.token || typeof header !== 'string' || header.length === 0) return false;
  const a = crypto.createHash('sha256').update(header).digest();
  const b = crypto.createHash('sha256').update(config.token).digest();
  return crypto.timingSafeEqual(a, b);
}

function send(res, status, obj) {
  if (res.writableEnded || res.destroyed) return;
  const body = JSON.stringify(obj);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'Cache-Control': 'no-store',
  });
  res.end(body);
}

function readJson(req, limit = 64 * 1024) {
  return new Promise((resolve, reject) => {
    let size = 0;
    let tooLarge = false;
    const chunks = [];
    req.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        tooLarge = true;
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (tooLarge) {
        return reject(Object.assign(new Error('Тело запроса слишком большое'), { status: 413 }));
      }
      if (size === 0) return resolve({});
      try {
        const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        resolve(parsed && typeof parsed === 'object' ? parsed : {});
      } catch (_) {
        reject(Object.assign(new Error('Некорректный JSON'), { status: 400 }));
      }
    });
    req.on('error', reject);
  });
}

function clipAnswer(text) {
  const s = String(text || '').trim();
  if (s.length <= config.maxAnswerChars) return s;
  let head = s.slice(0, config.maxAnswerChars);
  const cut = Math.max(head.lastIndexOf(' '), head.lastIndexOf('\n'));
  if (cut > config.maxAnswerChars * 0.6) head = head.slice(0, cut);
  return head.trimEnd() + '…';
}

function killChild(child) {
  if (!child) return;
  try {
    if (process.platform === 'win32' && child.pid) {
      const killer = spawn('taskkill', ['/pid', String(child.pid), '/T', '/F'], { windowsHide: true });
      killer.on('error', () => {
        try { child.kill(); } catch (_) {}
      });
    } else {
      child.kill('SIGKILL');
    }
  } catch (_) {
    try { child.kill(); } catch (_) {}
  }
}

function snapshotJob(job) {
  return {
    ok: true,
    id: job.id,
    status: job.status,
    answer: job.answer || '',
    error: job.error || '',
    elapsedMs: job.status === 'pending' ? Date.now() - job.startedAt : (job.elapsedMs || 0),
    startedAt: job.startedAt,
    finishedAt: job.finishedAt || null,
  };
}

function finishJob(job, status, answer, error) {
  if (job.status !== 'pending') return;
  job.status = status;
  job.answer = clipAnswer(answer || '');
  job.error = String(error || '').trim();
  job.finishedAt = Date.now();
  job.elapsedMs = job.finishedAt - job.startedAt;
  if (job.timer) {
    clearTimeout(job.timer);
    job.timer = null;
  }
  const snapshot = snapshotJob(job);
  if (status === 'done' || status === 'error') lastResult = snapshot;
  const waiters = job.waiters.splice(0);
  for (const resolve of waiters) {
    try { resolve(snapshot); } catch (_) {}
  }
  if (status === 'done') {
    log(`DONE id=${job.id} elapsed=${job.elapsedMs}ms answer_len=${job.answer.length}`);
  } else if (status === 'error') {
    log(`ERROR id=${job.id} elapsed=${job.elapsedMs}ms ${job.error.slice(0, 300)}`);
  } else {
    log(`CANCELLED id=${job.id} elapsed=${job.elapsedMs}ms`);
  }
}

function handleLine(job, line) {
  const s = String(line || '').trim();
  if (!s) return;
  let ev;
  try {
    ev = JSON.parse(s);
  } catch (_) {
    if (job.rawLines.length < 50) job.rawLines.push(s.slice(0, 500));
    return;
  }
  if (!ev || typeof ev !== 'object') return;
  if (ev.type === 'text' && ev.part && typeof ev.part.text === 'string') {
    const t = ev.part.text.trim();
    if (t) {
      job.texts.push(t);
      job.lastText = t;
    }
  } else if (ev.type === 'error') {
    const msg = (ev.error && (ev.error.message || ev.error.type)) || ev.message || 'Ошибка OpenCode';
    job.errorEvents.push(String(msg));
  }
}

function cancelCurrent(reason) {
  const job = currentJob;
  if (!job || job.status !== 'pending') return false;
  killChild(job.child);
  finishJob(job, 'cancelled', '', reason || 'Запрос отменён.');
  return true;
}

function startJob(text, opts = {}) {
  const prompt = String(text || '').trim();
  if (!prompt) throw Object.assign(new Error('Пустой запрос'), { status: 400 });
  if (prompt.length > 8000) throw Object.assign(new Error('Запрос слишком длинный (до 8000 символов)'), { status: 400 });
  if (!config.opencodePath) {
    throw Object.assign(new Error('В config.json не указан opencodePath — путь к opencode-cli.exe'), { status: 500 });
  }
  if (path.isAbsolute(config.opencodePath) && !fs.existsSync(config.opencodePath)) {
    throw Object.assign(new Error('opencode-cli.exe не найден: ' + config.opencodePath), { status: 500 });
  }

  cancelCurrent('Заменён новым запросом.');
  if (opts.new_session === true) continueNext = false;
  const useContinue = config.continueSession && continueNext;
  if (config.continueSession) continueNext = true;

  const args = ['run', '--format', 'json', '--title', config.title];
  if (useContinue) args.push('--continue');
  if (config.model) args.push('--model', config.model);
  if (config.agent) args.push('--agent', config.agent);
  if (config.autoApprove) args.push('--auto');
  args.push('--', prompt);

  const job = {
    id: crypto.randomBytes(8).toString('hex'),
    status: 'pending',
    startedAt: Date.now(),
    finishedAt: null,
    elapsedMs: 0,
    answer: '',
    error: '',
    texts: [],
    lastText: '',
    errorEvents: [],
    rawLines: [],
    waiters: [],
    child: null,
    timer: null,
  };
  currentJob = job;
  log(`ASK id=${job.id} len=${prompt.length} continue=${useContinue} new=${opts.new_session === true}`);

  let child;
  try {
    child = spawn(config.opencodePath, args, {
      cwd: config.workspace,
      windowsHide: true,
      env: process.env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
  } catch (err) {
    finishJob(job, 'error', '', 'Не удалось запустить OpenCode: ' + (err && err.message ? err.message : err));
    return job;
  }
  job.child = child;

  let stdoutBuf = '';
  let stderr = '';
  child.stdout.on('data', (chunk) => {
    stdoutBuf += chunk.toString('utf8');
    let idx;
    while ((idx = stdoutBuf.indexOf('\n')) >= 0) {
      const line = stdoutBuf.slice(0, idx);
      stdoutBuf = stdoutBuf.slice(idx + 1);
      handleLine(job, line);
    }
    if (stdoutBuf.length > 1024 * 1024) {
      if (job.rawLines.length < 50) job.rawLines.push(stdoutBuf.slice(0, 500));
      stdoutBuf = '';
    }
  });
  child.stderr.on('data', (chunk) => {
    if (stderr.length < 20000) stderr += chunk.toString('utf8');
  });
  child.on('error', (err) => {
    finishJob(job, 'error', '', 'Не удалось запустить OpenCode: ' + (err && err.message ? err.message : err));
  });
  child.on('close', (code) => {
    if (stdoutBuf.trim()) handleLine(job, stdoutBuf);
    if (job.status !== 'pending') return;
    if (code === 0) {
      const answer = job.lastText || job.texts.join('\n');
      if (answer.trim()) finishJob(job, 'done', answer, '');
      else if (job.errorEvents.length) finishJob(job, 'error', '', job.errorEvents[job.errorEvents.length - 1]);
      else finishJob(job, 'error', '', 'OpenCode вернул пустой ответ.');
    } else {
      const msg = job.errorEvents[job.errorEvents.length - 1] || stderr.trim() || `opencode завершился с кодом ${code}`;
      finishJob(job, 'error', '', msg);
    }
  });

  if (job.status === 'pending') {
    job.timer = setTimeout(() => {
      if (job.status !== 'pending') return;
      killChild(job.child);
      finishJob(job, 'error', '', `OpenCode не успел ответить за ${config.timeoutSec} секунд.`);
    }, config.timeoutSec * 1000);
  }
  return job;
}

function waitForJob(job, timeoutMs) {
  if (!job || job.status !== 'pending') return Promise.resolve(job ? snapshotJob(job) : null);
  return new Promise((resolve) => {
    let done = false;
    const finish = (snap) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      resolve(snap);
    };
    const timer = setTimeout(() => {
      const i = job.waiters.indexOf(finish);
      if (i >= 0) job.waiters.splice(i, 1);
      finish(snapshotJob(job));
    }, timeoutMs);
    job.waiters.push(finish);
  });
}

function findJob(id) {
  if (currentJob && currentJob.id === id) return currentJob;
  if (lastResult && lastResult.id === id) return lastResult;
  return null;
}

function statusPayload() {
  return {
    ok: true,
    service: 'jarvis-opencode-bridge',
    busy: !!(currentJob && currentJob.status === 'pending'),
    opencodePath: config.opencodePath,
    workspace: config.workspace,
    model: config.model || 'default',
    timeoutSec: config.timeoutSec,
    continueSession: config.continueSession,
    time: new Date().toISOString(),
  };
}

const server = http.createServer((req, res) => {
  const remote = normalizeIp(req.socket.remoteAddress);
  if (!isAllowed(remote)) {
    log(`DENY ${remote} ${req.method} ${req.url}`);
    return send(res, 403, { ok: false, error: 'Доступ только из локальной сети' });
  }
  if (!tokenOk(req.headers['x-token'])) {
    log(`AUTH FAIL ${remote} ${req.method} ${req.url}`);
    return send(res, 401, { ok: false, error: 'Неверный токен' });
  }

  let url;
  try {
    url = new URL(req.url, 'http://localhost');
  } catch (_) {
    return send(res, 400, { ok: false, error: 'Некорректный URL' });
  }
  const action = url.pathname.replace(/^\/+/, '').replace(/\/+$/, '').toLowerCase();
  const readActions = ['ping', 'status', 'result', 'wait', 'last'];
  const writeActions = ['ask', 'cancel', 'reset'];
  if (!readActions.includes(action) && !writeActions.includes(action)) {
    req.resume();
    return send(res, 404, { ok: false, error: 'Неизвестное действие' });
  }
  if (readActions.includes(action)) {
    if (req.method !== 'GET' && req.method !== 'POST') {
      return send(res, 405, { ok: false, error: 'Метод не поддерживается' });
    }
  } else if (req.method !== 'POST') {
    return send(res, 405, { ok: false, error: 'Метод не поддерживается' });
  }

  const handle = async () => {
    if (action === 'ping' || action === 'status') {
      req.resume();
      return send(res, 200, statusPayload());
    }
    if (action === 'ask') {
      const body = await readJson(req);
      const job = startJob(body.text, { new_session: body.new_session === true });
      if (job.status === 'error') {
        return send(res, 500, { ok: false, error: job.error || 'Не удалось запустить OpenCode' });
      }
      return send(res, 200, { ok: true, id: job.id, status: job.status });
    }
    if (action === 'result') {
      req.resume();
      const id = url.searchParams.get('id') || '';
      if (!id) {
        const snap = currentJob ? snapshotJob(currentJob) : (lastResult || { ok: true, status: 'idle' });
        return send(res, 200, snap);
      }
      const job = findJob(id);
      if (!job) return send(res, 404, { ok: false, error: 'Запрос не найден' });
      return send(res, 200, snapshotJob(job));
    }
    if (action === 'wait') {
      req.resume();
      const id = url.searchParams.get('id') || '';
      if (!id) return send(res, 400, { ok: false, error: 'Не указан id запроса' });
      const job = findJob(id);
      if (!job) return send(res, 404, { ok: false, error: 'Запрос не найден' });
      const timeoutMs = clampInt(url.searchParams.get('timeout_ms'), 1000, 20000, 12000);
      const snap = await waitForJob(job, timeoutMs);
      return send(res, 200, snap);
    }
    if (action === 'last') {
      req.resume();
      return send(res, 200, lastResult || { ok: true, status: 'none' });
    }
    if (action === 'cancel') {
      req.resume();
      const cancelled = cancelCurrent('Отменено пользователем.');
      return send(res, 200, { ok: true, cancelled });
    }
    if (action === 'reset') {
      req.resume();
      cancelCurrent('Начат новый разговор.');
      continueNext = false;
      return send(res, 200, { ok: true, reset: true });
    }
    req.resume();
    return send(res, 404, { ok: false, error: 'Неизвестное действие' });
  };

  handle().catch((err) => {
    log(`ERROR ${action} from ${remote}: ${err && err.stack ? err.stack : err}`);
    if (!res.headersSent) send(res, err.status || 500, { ok: false, error: err.message || String(err) });
  });
});

server.on('error', (err) => {
  log(`SERVER ERROR: ${err && err.stack ? err.stack : err}`);
  process.exitCode = 1;
});

server.listen(config.port, '0.0.0.0', () => {
  try { fs.writeFileSync(PID_PATH, String(process.pid), 'utf8'); } catch (_) {}
  log(`START pid=${process.pid} port=${config.port} allow=${config.allowCidr} opencode=${config.opencodePath} workspace=${config.workspace} timeout=${config.timeoutSec}s`);
});

function shutdown() {
  cancelCurrent('Сервис остановлен.');
  try { fs.unlinkSync(PID_PATH); } catch (_) {}
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 1000).unref();
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
process.on('uncaughtException', (err) => log(`UNCAUGHT ${err && err.stack ? err.stack : err}`));
process.on('unhandledRejection', (err) => log(`UNHANDLED ${err && err.stack ? err.stack : err}`));
