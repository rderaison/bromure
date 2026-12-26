// A simulated busy Bromure host for measuring the client's own cost (CPU
// work: scripts/perf.mjs). It speaks what the client speaks to a real one —
// SSH (curve25519-sha256, ssh-ed25519, aes128-gcm, as core/ssh/client.ts),
// the control verb's HTTP, the /state/subscribe push feed with v2 deltas and
// the 15 s uptime heartbeat (StatePushFeed.swift), guest commands over
// /vms/<id>/exec — with made-up data only: about 30 live sessions, 8 of them
// working, 2,300 archived. Never a real host.
//
//   node scripts/sim-host.mjs [--port 2420] [--live 30] [--working 8] [--archived 2300] [--off] [--sink] [--keys]
//
// --sink: the first workspace's file service takes uploads and throws the
// bytes away, keeping only each file's size: placed writes (`append` +
// `offset`, `size` in the answers), `rename`, `remove`, `mkdir`, `space`
// (2 TB free), as the new guest agent. Its Files pane lists what was copied.
// GET /sink says what came; POST /sink {"lose": n} makes the next n writes
// lose their answer (applied, then a 502), POST /sink {"slowMs": n} holds
// each write that long.
//
// --off: the last workspace ("Research") is off (Memory saver), and its
// files are read from its disk (POST /vms/<id>/file `list` / `read` with
// "offline": true, OfflineFiles.swift); /exec on it fails as on a real host.
// Its home holds names Windows can't store (a colon, a trailing dot, CON,
// two names differing only by case) to try saving and dragging them out.
//
// --keys: the session keys panel's GET/POST /profiles/<id>/keys
// (session-keys.md): the first workspace has four keys, the second two more
// that the first is offered; adds, copies, removes, 409 for a key that's
// there with another value, 400 for a bad one, `restart` after an SSH, AWS
// or Kubernetes key while it runs (POST /vms/<id>/reboot clears it). Only a
// hash of each secret is kept, and none is ever logged.
//
// Driven over http://127.0.0.1:<port+1>:
//   POST /mode {"churn":bool,"grow":bool}  one state change a second; the
//        opened chat's transcript grows by a line a second
//   GET  /stats  requests and bytes since the last GET /stats
//   GET  /chat   the session whose transcript grows (open it in the client)
import net from 'node:net';
import http from 'node:http';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const arg = (k, d) => { const i = process.argv.indexOf('--' + k); return i >= 0 ? process.argv[i + 1] : d; };
const PORT = +arg('port', 2420);
const LIVE = +arg('live', 30), WORKING = +arg('working', 8), ARCHIVED = +arg('archived', 2300);
const log = (...a) => console.log('[sim]', ...a);

// ── made-up data ──────────────────────────────────────────────────────────

let seed = 7;
const rnd = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
const pick = a => a[Math.floor(rnd() * a.length)];
const uuid = () => {
  const h = Array.from({ length: 32 }, () => Math.floor(rnd() * 16).toString(16)).join('');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-a${h.slice(17, 20)}-${h.slice(20, 32)}`.toUpperCase();
};
const NOW = Date.now();
const iso = ms => new Date(ms).toISOString();
const WORDS = ['retry', 'payment', 'webhook', 'cache', 'login', 'migration', 'flaky test', 'docs', 'billing', 'search',
  'upload', 'export', 'dark mode', 'onboarding', 'rate limit', 'metrics', 'queue', 'sync', 'parser', 'release notes'];
const VERBS = ['Fix', 'Add', 'Refactor', 'Investigate', 'Speed up', 'Document', 'Remove', 'Rewrite', 'Test', 'Port'];
const title = () => `${pick(VERBS)} ${pick(WORDS)} ${pick(WORDS)}`;
const COLORS = [['blue', '#3B82F6'], ['green', '#22C55E'], ['orange', '#F97316'], ['purple', '#A855F7'], ['pink', '#EC4899'], ['teal', '#14B8A6']];
const TOOLS = ['claude', 'claude', 'claude', 'codex', 'grok', 'kimi'];

const workspaces = COLORS.map(([color, hex], i) => ({
  id: uuid(), name: ['Backend', 'Frontend', 'Infra', 'Data', 'Mobile', 'Research'][i], color, accentHex: hex,
  tool: 'claude', state: 'running', cpuCount: 8, memoryGB: 16,
  readyTools: [{ tool: 'claude', authMode: 'subscription' }, { tool: 'codex', authMode: 'apiKey' }],
  comments: '', sandboxed: false, compromised: false,
}));
const sessions = [];
const tabsOf = new Map(workspaces.map(w => [w.id, []]));
for (let i = 0; i < LIVE; i++) {
  const w = workspaces[i % workspaces.length];
  const tabs = tabsOf.get(w.id);
  const tool = i < WORKING ? 'claude' : pick(TOOLS);
  const index = tabs.length + 1;
  const started = NOW - Math.floor(rnd() * 6 * 3600e3);
  tabs.push({ index, title: tool, process: tool, tool, agentStatus: i < WORKING ? 'working' : 'done', active: index === 1,
              cwd: `/home/user/src/${w.name.toLowerCase()}-${i}`, isGitRepo: true, repoRoot: `/home/user/src/${w.name.toLowerCase()}-${i}` });
  sessions.push({
    id: uuid(), profileID: w.id, title: title(), tool, cwd: `/home/user/src/${w.name.toLowerCase()}-${i}`,
    windowIndex: index, windowID: '@' + (index + 10), createdAt: iso(started), activeAt: iso(NOW - Math.floor(rnd() * 600e3)),
    lastSeenAt: iso(NOW), agentSeenAt: iso(NOW), agentAlive: true, agentTranscriptID: uuid().toLowerCase(),
    replies: 3 + Math.floor(rnd() * 40), readReplies: 3, userTitled: rnd() < 0.3,
  });
}
for (let i = 0; i < ARCHIVED; i++) {
  const w = pick(workspaces);
  const created = NOW - Math.floor((3 + rnd() * 240) * 86400e3);
  const ended = created + Math.floor(rnd() * 8 * 3600e3);
  sessions.push({
    id: uuid(), profileID: w.id, title: title(), tool: pick(TOOLS), cwd: `/home/user/src/${w.name.toLowerCase()}-${i % 50}`,
    createdAt: iso(created), activeAt: iso(ended), lastSeenAt: iso(ended), agentSeenAt: iso(ended),
    endedAt: iso(ended), archivedAt: iso(ended + 3600e3), agentAlive: false, agentTranscriptID: uuid().toLowerCase(),
    replies: 5 + Math.floor(rnd() * 80), readReplies: 5 + Math.floor(rnd() * 80), userTitled: rnd() < 0.3,
    ...(rnd() < 0.2 ? { worktree: { branch: `wt/${pick(WORDS).replace(' ', '-')}-${i}`, base: 'main' } } : {}),
  });
}
const OFF = process.argv.includes('--off');
const offWS = OFF ? workspaces[workspaces.length - 1] : null;
if (offWS) { offWS.state = 'off'; tabsOf.set(offWS.id, [{ index: 1, active: true, cwd: '/home/user', title: 'bash', process: 'bash' }]); }
const OFF_FILES = {
  '/home/user': [['src', true], ['.git', true], ['README.md', false], ['notes:v2.txt', false], ['draft.', false],
                 ['CON', false], ['con.txt', false], ['Readme.MD', false], ['a<b>|?*.md', false]],
  '/home/user/src': [['main.py', false]],
};
const offText = name => `# ${name}\n\nRead from the disk of a VM that's off (sim-host --off).\n`;
const SINK = process.argv.includes('--sink');
const sinkWS = SINK ? workspaces.find(w => w.state === 'running') ?? workspaces[0] : null;
const SINK_HOME = '/home/user';
/** guest path → size; the bytes themselves are thrown away. */
const sinkFiles = new Map();
const sinkDirs = new Set([SINK_HOME, '/tmp', '/home/ubuntu/.bromure/drops']);
const sink = { writes: 0, bytes: 0, resent: 0, lose: 0, slowMs: 0, maxPiece: 0, ops: {} };
if (sinkWS) { sinkWS.state = 'running'; tabsOf.set(sinkWS.id, [{ index: 1, active: true, cwd: SINK_HOME, title: 'bash', process: 'bash' }]); }

/** The new guest agent's file service, without the bytes. */
function sinkOp(op) {
  sink.ops[op.op] = (sink.ops[op.op] ?? 0) + 1;
  const parent = p => p.slice(0, p.lastIndexOf('/')) || '/';
  switch (op.op) {
    case 'write': {
      // base64 length → bytes, without decoding 8 MB to throw it away.
      const d = String(op.data ?? ''), pad = d.endsWith('==') ? 2 : d.endsWith('=') ? 1 : 0;
      const n = d.length / 4 * 3 - pad;
      sink.writes++; sink.bytes += n; sink.maxPiece = Math.max(sink.maxPiece, n);
      if (!sinkDirs.has(parent(op.path))) return [409, { error: `[Errno 2] No such file or directory: '${op.path}'` }];
      if (!op.append) { sinkFiles.set(op.path, n); return [200, { ok: true, size: n }]; }
      const cur = sinkFiles.get(op.path);
      if (cur == null) return [409, { error: `[Errno 2] No such file or directory: '${op.path}'` }];
      if (typeof op.offset === 'number') {
        if (op.offset > cur) return [409, { error: `[Errno 22] Invalid argument: offset ${op.offset} is past the end (${cur})` }];
        if (op.offset < cur) sink.resent++;
        const size = Math.max(cur, op.offset + n);
        sinkFiles.set(op.path, size);
        return [200, { ok: true, size }];
      }
      sinkFiles.set(op.path, cur + n);
      return [200, { ok: true }];
    }
    case 'rename': {
      const cur = sinkFiles.get(op.path);
      if (cur == null) return [409, { error: `[Errno 2] No such file or directory: '${op.path}'` }];
      sinkFiles.delete(op.path); sinkFiles.set(op.dest, cur);
      return [200, { ok: true }];
    }
    case 'remove': sinkFiles.delete(op.path); return [200, { ok: true }];
    case 'mkdir': sinkDirs.add(op.path); return [200, { ok: true }];
    case 'space': return [200, { free: 2e12 }];
    default: return [409, { error: `unknown file op: ${op.op}` }];
  }
}
/** The Files pane's listing (FileExplorerModel.listCommand) of the sink's folders. */
function sinkListing(command) {
  const dirs = [...command.matchAll(/printf '\\002%s\\001' '([^']*)'/g)].map(m => m[1]);
  let out = '\x03';
  for (const d of dirs) {
    out += '\x02' + d + '\x01';
    for (const sub of sinkDirs) if (sub !== d && sub.slice(0, sub.lastIndexOf('/')) === d) out += 'd' + sub.slice(d.length + 1) + '\0';
    for (const f of sinkFiles.keys()) if (f.slice(0, f.lastIndexOf('/')) === d) out += 'f' + f.slice(d.length + 1) + '\0';
  }
  return Buffer.from(out + '\x03', 'utf8').toString('base64');
}

const vms = workspaces.map((w, i) => ({
  id: w.id, name: w.name, shortId: w.id.slice(0, 8).toLowerCase(), state: w.state, ip: `192.168.64.${10 + i}`,
  uptimeSeconds: 3600 * (5 + i), tabs: tabsOf.get(w.id), cpu: 12, load: 0.4,
  memUsedKB: 4e6, memTotalKB: 16e6, diskUsedKB: 30e6, diskTotalKB: 100e6, listeningPorts: [],
}));
let generation = 1;
const epoch = uuid();
const state = () => ({
  version: 1, build: { version: '9.9.9', build: 'sim' }, supportsPush: true, teleport: true,
  agents: ['claude', 'codex', 'grok', 'kimi', 'omp', 'hermes', 'muse'], modelProviders: ['anthropic', 'openai', 'meta'],
  generation, epoch, workspacesListed: true, workspaces, vms, agentSessions: sessions,
  gridLayout: { autoFill: true, cells: [] }, automations: { automations: [], runs: [], findings: [], watches: [] },
  tasks: { tasks: [] }, pendingPrompts: [], agentRooms: [], delegations: [], instructionPresets: [],
});

// The opened chat: the first working session. Its transcript is a real file
// so the guest's own Python reader (sent in the command) reads it as it would.
const chat = sessions[0];
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-sim-'));
const transcript = path.join(dir, chat.agentTranscriptID + '.jsonl');
let line = 0;
function transcriptLine() {
  const n = line++;
  const at = iso(NOW - 3 * 3600e3 + n * 2000);
  const id = `t${n}`;
  switch (n % 4) {
    case 0: return { type: 'user', message: { role: 'user', content: `Step ${n}: ${title()}, then run the tests and tell me what changed in ${pick(WORDS)}.` }, uuid: 'u' + id, timestamp: at, sessionId: 's1' };
    case 1: return { type: 'assistant', message: { role: 'assistant', content: [{ type: 'text', text: `Looking at the ${pick(WORDS)} code. ${'The change keeps the old behaviour for existing callers and adds a guard for the new case. '.repeat(3)}` }] }, uuid: 'a' + id, timestamp: at, sessionId: 's1' };
    case 2: return { type: 'assistant', message: { role: 'assistant', content: [{ type: 'tool_use', id: 'tu' + n, name: 'Bash', input: { command: `npm test -- ${pick(WORDS).replace(' ', '-')}`, description: 'Run the tests' } }] }, uuid: 'a' + id, timestamp: at, sessionId: 's1' };
    default: return { type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'tu' + (n - 1), content: ` ✓ test/${pick(WORDS)}.test.ts (12)\n`.repeat(8) + ' Test Files  8 passed (8)\n      Tests  96 passed (96)' }] }, uuid: 'u' + id, timestamp: at, sessionId: 's1' };
  }
}
{
  const lines = [];
  let bytes = 0;
  while (bytes < 1_200_000) { const l = JSON.stringify(transcriptLine()) + '\n'; lines.push(l); bytes += l.length; }
  fs.writeFileSync(transcript, lines.join(''));
}
log(`state ${(JSON.stringify(state()).length / 1e6).toFixed(2)} MB, ${sessions.length} sessions; chat ${chat.id} (${fs.statSync(transcript).size} B)`);

// ── changes ───────────────────────────────────────────────────────────────

const subscribers = new Set();
let mode = { churn: false, grow: false };
function push(ops) {
  generation++;
  const body = Buffer.from(JSON.stringify({ v: 2, ops, generation, epoch }));
  for (const s of subscribers) s.frame(body, true);
}
let tick = 0;
setInterval(() => {
  tick++;
  if (mode.churn) {
    // One change a second, as on a busy host: a working session moves on, a
    // machine's load with it.
    const i = 1 + (tick % (WORKING - 1));
    sessions[i].activeAt = iso(Date.now());
    const v = tick % vms.length;
    vms[v].cpu = 5 + (tick * 7) % 60;
    push([[['agentSessions', i, 'activeAt'], sessions[i].activeAt], [['vms', v, 'cpu'], vms[v].cpu]]);
  } else if (tick % 15 === 0) {
    for (const vm of vms) vm.uptimeSeconds += 15;
    push(vms.map((vm, i) => [['vms', i, 'uptimeSeconds'], vm.uptimeSeconds]));
  }
  if (mode.grow) fs.appendFileSync(transcript, JSON.stringify(transcriptLine()) + '\n');
}, 1000);

// ── the control API ───────────────────────────────────────────────────────

const stats = new Map();
const count = (k, bytes) => { const s = stats.get(k) ?? { n: 0, bytes: 0 }; s.n++; s.bytes += bytes; stats.set(k, s); };

function guest(command) {
  if (command.includes('#{pane_current_path}')) {
    const w = +(/^i=(\d+);/.exec(command)?.[1] ?? 1);
    const s = sessions.find(x => x.windowIndex === w && !x.archivedAt) ?? chat;
    const started = Math.floor(Date.parse(s.createdAt) / 1000);
    return { kind: 'floor probe', stdout: `${s.cwd}\n${started - 10800}\n\n0\n${started}\n` };
  }
  const py = /python3 - "\$f" ('(?:[^']|'\\'')*'|\S+) (-?\d+) (\d+) (tail|earlier) <<'BROMURE_PY'[^\n]*\n([\s\S]*?)\nBROMURE_PY/.exec(command);
  if (py) {
    const known = py[1].startsWith("'") ? py[1].slice(1, -1).replaceAll("'\\''", "'") : py[1];
    const out = execFileSync('python3', ['-', transcript, known, py[2], py[3], py[4]], { input: py[5], maxBuffer: 64 << 20 });
    return { kind: 'transcript ' + py[4], stdout: `${transcript}\n\n` + out.toString('utf8') };
  }
  return { kind: 'guest: ' + command.replace(/\s+/g, ' ').slice(0, 60), stdout: '' };
}

// ── --keys ────────────────────────────────────────────────────────────────

const KEYS = process.argv.includes('--keys');
const hashOf = secret => crypto.createHash('sha256').update(String(secret)).digest('hex');
const keysOf = new Map(workspaces.map(w => [w.id, []]));
const restartOf = new Map();
const keyCalls = {};
const GIT_TITLE = { 'github.com': 'GitHub', 'gitlab.com': 'GitLab', 'bitbucket.org': 'Bitbucket' };
const BOOT = ['ssh', 'aws', 'kubernetes'];
if (KEYS) {
  const mk = (kind, title, hosts, o = {}) => ({ ref: o.ref ?? `${kind}:${uuid().toLowerCase()}`, kind, title, hosts, asks: !!o.asks, removable: o.removable ?? true, id: o.id ?? title, hash: hashOf(title) });
  keysOf.get(workspaces[0].id).push(mk('git', 'GitHub', ['github.com'], { id: 'github.com' }), mk('aws', 'AWS', ['amazonaws.com'], { asks: true, ref: 'aws', id: 'aws' }),
    mk('database', 'Postgres, staging', ['db.staging.example.com'], { removable: false }), mk('manual', 'NPM_TOKEN', ['registry.npmjs.org'], { id: 'NPM_TOKEN' }));
  keysOf.get(workspaces[1].id).push(mk('linear', 'Linear', ['api.linear.app'], { ref: 'linear', id: 'linear' }), mk('digitalOcean', 'DigitalOcean', ['api.digitalocean.com'], { ref: 'do', id: 'digitalOcean' }));
}
const publicKey = k => ({ ref: k.ref, kind: k.kind, title: k.title, hosts: k.hosts, asks: k.asks, removable: k.removable });
function keysAnswer(w, extra = {}) {
  const mine = keysOf.get(w.id);
  const offers = [];
  for (const o of workspaces) {
    if (o.id === w.id) continue;
    for (const k of keysOf.get(o.id)) if (!mine.some(m => m.kind === k.kind && m.id === k.id) && offers.length < 6)
      offers.push({ from: o.id, workspace: o.name, ref: k.ref, kind: k.kind, title: k.title });
  }
  return { ok: true, name: w.name, running: w.state === 'running', restart: !!restartOf.get(w.id), keys: mine.map(publicKey), offers, ...extra };
}
/** A NewKey as the server would store it, or a reason it's refused. */
function readNewKey(k) {
  const need = (...f) => f.every(x => typeof k[x] === 'string' && k[x].trim());
  if (!k || typeof k.secret !== 'string' || !k.secret.trim()) return 'A key has no value.';
  switch (k.kind) {
    case 'git': return need('host') ? { kind: 'git', id: k.host, title: GIT_TITLE[k.host] ?? k.host, hosts: [k.host] } : 'A Git token needs its host.';
    case 'linear': return { kind: 'linear', id: 'linear', title: 'Linear', hosts: ['api.linear.app'] };
    case 'digitalOcean': return { kind: 'digitalOcean', id: 'digitalOcean', title: 'DigitalOcean', hosts: ['api.digitalocean.com'] };
    case 'aws': return need('id') ? { kind: 'aws', id: 'aws', title: 'AWS', hosts: ['amazonaws.com'] } : 'AWS keys need the access key ID.';
    case 'twilio': return need('id') ? { kind: 'twilio', id: 'twilio', title: 'Twilio', hosts: ['api.twilio.com'] } : 'A Twilio key needs its SID.';
    case 'docker': return need('host', 'username') ? { kind: 'docker', id: k.host, title: k.host, hosts: [k.host] } : 'A registry login needs its host and user name.';
    case 'manual': return need('variable') && /^[A-Za-z_][A-Za-z0-9_]*$/.test(k.variable) && Array.isArray(k.hosts) && k.hosts.length
      ? { kind: 'manual', id: k.variable, title: k.name || k.variable, hosts: k.hosts.map(String) } : 'A key needs a variable name and at least one website.';
    case 'kubernetes': {
      const ctx = /current-context:\s*(\S+)/.exec(k.secret)?.[1], server = /server:\s*https?:\/\/([^\s:/]+)/.exec(k.secret)?.[1];
      return /clusters:/.test(k.secret) && ctx ? { kind: 'kubernetes', id: ctx, title: `Kubernetes, ${ctx}`, hosts: server ? [server] : [] } : 'That kubeconfig has no current context.';
    }
    default: return `Unknown kind of key: ${String(k.kind)}`;
  }
}
function keysRoute(method, p, body, reply) {
  const m = /^\/profiles\/([^/]+)\/keys$/.exec(p);
  if (!m) return false;
  const w = workspaces.find(x => x.id.toUpperCase() === decodeURIComponent(m[1]).toUpperCase());
  if (!w) { reply(404, { ok: false, error: 'No such workspace' }); return true; }
  keyCalls[method] = (keyCalls[method] ?? 0) + 1;
  if (method === 'GET') { reply(200, keysAnswer(w)); return true; }
  let b = {}; try { b = JSON.parse(body || '{}'); } catch {}
  const mine = keysOf.get(w.id);
  const bootAdded = kind => { if (BOOT.includes(kind) && w.state === 'running') restartOf.set(w.id, true); };
  if (b.op === 'add') {
    const read = (Array.isArray(b.keys) ? b.keys : []).map(k => [k, readNewKey(k)]);
    const bad = read.find(([, r]) => typeof r === 'string');
    if (!read.length || bad) { reply(400, { ok: false, error: bad ? bad[1] : 'No keys.' }); return true; }
    const exists = read.filter(([k, r]) => mine.some(x => x.kind === r.kind && x.id === r.id && x.hash !== hashOf(k.secret))).map(([, r]) => r.title);
    if (exists.length && !b.replace) { reply(409, { ok: false, exists, error: `${exists.join(', ')} ${exists.length > 1 ? 'are' : 'is'} there already with another value.` }); return true; }
    const added = [];
    for (const [k, r] of read) {
      const i = mine.findIndex(x => x.kind === r.kind && x.id === r.id);
      if (i >= 0 && mine[i].hash === hashOf(k.secret)) continue;          // the same: left as it is
      const key = { ref: `${r.kind}:${uuid().toLowerCase()}`, kind: r.kind, title: r.title, hosts: r.hosts, asks: false, removable: true, id: r.id, hash: hashOf(k.secret) };
      if (i >= 0) mine[i] = { ...key, ref: mine[i].ref }; else { mine.unshift(key); added.push(key.ref); }
      bootAdded(r.kind);
    }
    reply(200, keysAnswer(w, { added })); return true;
  }
  if (b.op === 'copy') {
    const fw = workspaces.find(x => x.id.toUpperCase() === String(b.from).toUpperCase());
    const from = fw ? keysOf.get(fw.id) : null;
    const k = from?.find(x => x.ref === b.ref);
    if (!k) { reply(400, { ok: false, error: 'That key isn’t there any more.' }); return true; }
    if (mine.some(x => x.kind === k.kind && x.id === k.id)) { reply(409, { ok: false, exists: [k.title], error: `${k.title} is there already.` }); return true; }
    const key = { ...k, ref: `${k.kind}:${uuid().toLowerCase()}` };
    mine.unshift(key); bootAdded(k.kind);
    reply(200, keysAnswer(w, { added: [key.ref] })); return true;
  }
  if (b.op === 'remove') {
    const i = mine.findIndex(x => x.ref === b.ref);
    if (i < 0) { reply(200, keysAnswer(w)); return true; }
    if (!mine[i].removable) { reply(400, { ok: false, error: `${mine[i].title} can only be removed in All Settings.` }); return true; }
    mine.splice(i, 1);
    reply(200, keysAnswer(w)); return true;
  }
  reply(400, { ok: false, error: 'Unknown op.' }); return true;
}

function route(method, url, body, reply, stream) {
  const p = url.split('?')[0];
  if (KEYS && keysRoute(method, p, body, reply)) return;
  if (KEYS && method === 'POST' && /^\/vms\/[^/]+\/reboot$/.test(p)) {
    const id = decodeURIComponent(p.split('/')[2]).toUpperCase();
    for (const w of workspaces) if (w.id.toUpperCase() === id) restartOf.delete(w.id);
    return reply(200, { ok: true });
  }
  if (method === 'GET' && p === '/state') return reply(200, state());
  if (method === 'GET' && p === '/state/subscribe') return stream();
  const off = offWS && p.toUpperCase().startsWith(`/VMS/${offWS.id.toUpperCase()}/`);
  if (off && p.endsWith('/exec')) return reply(409, { error: `VM not running: ${offWS.name}` });
  if (off && method === 'POST' && p.endsWith('/file')) {
    let b = {}; try { b = JSON.parse(body || '{}'); } catch {}
    const op = b.op ?? {};
    if (op.op === 'list') {
      const e = OFF_FILES[op.path];
      if (!e) return reply(404, { error: `No such folder: ${op.path}` });
      return reply(200, { offline: true, entries: e.map(([name, dir]) => ({ name, dir, link: false, size: dir ? 0 : offText(name).length, mtime: NOW / 1000 })) });
    }
    if (op.op === 'read') {
      const name = String(op.path).split('/').pop();
      const data = Buffer.from(offText(name)), at = op.offset ?? 0;
      return reply(200, { offline: true, data: data.subarray(at, at + (op.length ?? data.length)).toString('base64'), size: data.length, eof: at + (op.length ?? data.length) >= data.length });
    }
    return reply(409, { error: `VM not running: ${offWS.name}` });
  }
  const toSink = sinkWS && p.toUpperCase().startsWith(`/VMS/${sinkWS.id.toUpperCase()}/`);
  if (toSink && method === 'POST' && p.endsWith('/file')) {
    let b = {}; try { b = JSON.parse(body || '{}'); } catch {}
    const op = b.op ?? {};
    const [status, answer] = sinkOp(op);
    const send = () => {
      // Applied, but the answer is lost on the way: the client must send it again.
      if (op.op === 'write' && sink.lose > 0) { sink.lose--; return reply(502, { error: 'bad gateway (sim-host --sink lost this answer)' }); }
      reply(status, answer);
    };
    if (op.op === 'write' && sink.slowMs) setTimeout(send, sink.slowMs); else send();
    return;
  }
  if (toSink && method === 'POST' && p.endsWith('/exec')) {
    let b = {}; try { b = JSON.parse(body || '{}'); } catch {}
    const cmd = String(b.command ?? '');
    if (cmd.includes("printf '\\002%s\\001'") && cmd.includes('find -L')) return reply(200, { exitCode: 0, stdout: sinkListing(cmd), stderr: '' });
  }
  if (method === 'POST' && /^\/vms\/[^/]+\/exec$/.test(p)) {
    let b = {}; try { b = JSON.parse(body || '{}'); } catch {}
    if (b.interactive) return reply(404, { error: 'no terminals here' });
    const g = guest(String(b.command ?? ''));
    count(g.kind, g.stdout.length);
    return reply(200, { exitCode: 0, stdout: g.stdout, stderr: '' });
  }
  if (method === 'GET' && p === '/health') return reply(200, { ok: true });
  return reply(404, { error: 'not simulated: ' + p });
}

// ── SSH ───────────────────────────────────────────────────────────────────

const M = { DISCONNECT: 1, IGNORE: 2, SERVICE_REQUEST: 5, SERVICE_ACCEPT: 6, KEXINIT: 20, NEWKEYS: 21, ECDH_INIT: 30, ECDH_REPLY: 31,
  AUTH_REQUEST: 50, AUTH_FAILURE: 51, AUTH_SUCCESS: 52, GLOBAL_REQUEST: 80, REQUEST_FAILURE: 82,
  OPEN: 90, OPEN_OK: 91, OPEN_FAIL: 92, WINDOW_ADJUST: 93, DATA: 94, EOF: 96, CLOSE: 97, REQUEST: 98, SUCCESS: 99, FAILURE: 100 };
const SERVER_VERSION = 'SSH-2.0-BromureSim_1.0';
const hostKey = crypto.generateKeyPairSync('ed25519');
const hostRaw = Buffer.from(hostKey.publicKey.export({ format: 'jwk' }).x, 'base64url');

class W {
  constructor() { this.parts = []; }
  byte(b) { this.parts.push(Buffer.from([b])); return this; }
  u32(n) { const b = Buffer.alloc(4); b.writeUInt32BE(n >>> 0); this.parts.push(b); return this; }
  bool(v) { return this.byte(v ? 1 : 0); }
  string(s) { const b = Buffer.isBuffer(s) ? s : Buffer.from(s); this.u32(b.length); this.parts.push(b); return this; }
  names(a) { return this.string(a.join(',')); }
  mpint(b) { let i = 0; while (i < b.length - 1 && b[i] === 0) i++; b = b.subarray(i); if (b[0] & 0x80) b = Buffer.concat([Buffer.from([0]), b]); return this.string(b); }
  raw(b) { this.parts.push(b); return this; }
  done() { return Buffer.concat(this.parts); }
}
class R {
  constructor(b) { this.b = b; this.o = 0; }
  byte() { return this.b[this.o++]; }
  u32() { const v = this.b.readUInt32BE(this.o); this.o += 4; return v; }
  bool() { return this.byte() !== 0; }
  string() { const n = this.u32(); const v = this.b.subarray(this.o, this.o + n); this.o += n; return v; }
  text() { return this.string().toString('utf8'); }
}
const bump = iv => { for (let i = 11; i >= 4; i--) { iv[i] = (iv[i] + 1) & 0xff; if (iv[i]) break; } };

net.createServer(sock => {
  sock.setNoDelay(true);
  let inbuf = Buffer.alloc(0), clientVersion = null, iC = null, iS = null, sessionID = null;
  let out = null, inn = null, nextIn = null;
  const channels = new Map();
  let nextID = 0;

  function send(payload) {
    const base = out ? 1 + payload.length : 5 + payload.length;
    const block = out ? 16 : 8;
    let pad = block - (base % block); if (pad < 4) pad += block;
    const body = Buffer.concat([Buffer.from([pad]), payload, crypto.randomBytes(pad)]);
    const len = Buffer.alloc(4); len.writeUInt32BE(body.length);
    if (!out) { sock.write(Buffer.concat([len, body])); return; }
    const c = crypto.createCipheriv(out.alg, out.key, out.iv); c.setAAD(len);
    const ct = Buffer.concat([c.update(body), c.final(), c.getAuthTag()]);
    bump(out.iv);
    sock.write(Buffer.concat([len, ct]));
  }

  function kexinit() {
    iS = new W().byte(M.KEXINIT).raw(crypto.randomBytes(16)).names(['curve25519-sha256', 'curve25519-sha256@libssh.org']).names(['ssh-ed25519'])
      .names(['aes128-gcm@openssh.com']).names(['aes128-gcm@openssh.com']).names(['hmac-sha2-256']).names(['hmac-sha2-256'])
      .names(['none']).names(['none']).names([]).names([]).bool(false).u32(0).done();
    send(iS);
  }

  function onECDH(r) {
    const qc = r.string();
    const eph = crypto.generateKeyPairSync('x25519');
    const qs = Buffer.from(eph.publicKey.export({ format: 'jwk' }).x, 'base64url');
    const peer = crypto.createPublicKey({ key: { kty: 'OKP', crv: 'X25519', x: qc.toString('base64url') }, format: 'jwk' });
    const shared = crypto.diffieHellman({ privateKey: eph.privateKey, publicKey: peer });
    const K = new W().mpint(shared).done();
    const ks = new W().string('ssh-ed25519').string(hostRaw).done();
    const H = crypto.createHash('sha256').update(new W().string(clientVersion).string(SERVER_VERSION).string(iC).string(iS)
      .string(ks).string(qc).string(qs).raw(K).done()).digest();
    sessionID ??= H;
    const sig = crypto.sign(null, H, hostKey.privateKey);
    send(new W().byte(M.ECDH_REPLY).string(ks).string(qs).string(new W().string('ssh-ed25519').string(sig).done()).done());
    const derive = (letter, n) => crypto.createHash('sha256').update(Buffer.concat([K, H, Buffer.from(letter), sessionID])).digest().subarray(0, n);
    send(Buffer.from([M.NEWKEYS]));
    out = { alg: 'aes-128-gcm', iv: Buffer.from(derive('B', 12)), key: derive('D', 16) };
    nextIn = { alg: 'aes-128-gcm', iv: Buffer.from(derive('A', 12)), key: derive('C', 16) };
  }

  // One control request per exec channel: read the HTTP request, answer it.
  function channelData(ch, d) {
    // Kept as pieces, joined once the body is all there: an 8 MB upload
    // piece arrives in 32 KB packets.
    (ch.parts ??= []).push(d); ch.total = (ch.total ?? 0) + d.length;
    ch.consumed += d.length;
    if (ch.consumed > 1 << 20) { send(new W().byte(M.WINDOW_ADJUST).u32(ch.peer).u32(ch.consumed).done()); ch.consumed = 0; }
    if (ch.handled) return;
    if (ch.he == null) {
      const head = Buffer.concat(ch.parts); ch.parts = [head];
      const he = head.indexOf('\r\n\r\n');
      if (he < 0) return;
      ch.he = he;
    }
    const he = ch.he;
    const first = ch.parts[0];
    const head = first.subarray(0, he).toString('utf8').split('\r\n');
    const [method, url] = head[0].split(' ');
    const headers = Object.fromEntries(head.slice(1).map(l => { const i = l.indexOf(':'); return [l.slice(0, i).trim().toLowerCase(), l.slice(i + 1).trim()]; }));
    const len = +(headers['content-length'] ?? 0);
    if (ch.total < he + 4 + len) return;
    ch.handled = true;
    ch.inbuf = Buffer.concat(ch.parts); ch.parts = null;
    const body = ch.inbuf.subarray(he + 4, he + 4 + len).toString('utf8');
    const gz = headers['x-bromure-gzip'] === '1';
    const reply = (status, obj) => {
      let b = Buffer.from(JSON.stringify(obj));
      let extra = '';
      if (gz && b.length > 512) { b = zlib.deflateRawSync(b); extra = 'X-Bromure-Gzip: 1\r\n'; }
      count(`${method} ${url.split('?')[0].replace(/[0-9A-F-]{36}/gi, '<id>')}`, b.length);
      write(ch, Buffer.concat([Buffer.from(`HTTP/1.1 ${status} ${status === 200 ? 'OK' : 'Error'}\r\nContent-Type: application/json\r\nContent-Length: ${b.length}\r\n${extra}\r\n`), b]));
      end(ch);
    };
    const stream = () => {
      count('subscribe', 0);
      write(ch, Buffer.from('HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\r\n'));
      ch.frame = (json, delta) => {
        let payload = json, flag = delta ? 2 : 0;
        const z = zlib.deflateRawSync(json);
        if (z.length < json.length) { payload = z; flag |= 1; }
        const h = Buffer.alloc(5); h.writeUInt32BE(payload.length + 1); h[4] = flag;
        count(delta ? 'push delta' : 'push whole', payload.length);
        write(ch, Buffer.concat([h, payload]));
      };
      subscribers.add(ch);
      ch.frame(Buffer.from(JSON.stringify(state())), false);
    };
    route(method, url, body, reply, stream);
  }
  function write(ch, buf) { ch.queue.push(buf); flush(ch); }
  function flush(ch) {
    while (ch.queue.length && ch.window > 0 && !ch.closed) {
      let b = ch.queue[0];
      const n = Math.min(b.length, ch.window, ch.maxPacket - 64);
      send(new W().byte(M.DATA).u32(ch.peer).string(b.subarray(0, n)).done());
      ch.window -= n;
      if (n === b.length) ch.queue.shift(); else ch.queue[0] = b.subarray(n);
    }
    if (!ch.queue.length && ch.ending && !ch.closed) {
      send(new W().byte(M.EOF).u32(ch.peer).done());
      send(new W().byte(M.CLOSE).u32(ch.peer).done());
      ch.closed = true;
    }
  }
  function end(ch) { ch.ending = true; flush(ch); }

  function dispatch(p) {
    const r = new R(p); const t = r.byte();
    switch (t) {
      case M.KEXINIT: iC = p; if (!iS) kexinit(); return;
      case M.ECDH_INIT: return onECDH(r);
      case M.NEWKEYS: inn = nextIn; return;
      case M.SERVICE_REQUEST: return send(new W().byte(M.SERVICE_ACCEPT).string(r.text()).done());
      case M.AUTH_REQUEST: return send(Buffer.from([M.AUTH_SUCCESS]));      // any key: it's a test host
      case M.GLOBAL_REQUEST: { r.text(); if (r.bool()) send(Buffer.from([M.REQUEST_FAILURE])); return; }
      case M.IGNORE: return;
      case M.OPEN: {
        r.text(); const peer = r.u32(), window = r.u32(), maxPacket = r.u32();
        const id = nextID++;
        channels.set(id, { id, peer, window, maxPacket, inbuf: Buffer.alloc(0), consumed: 0, queue: [], handled: false, closed: false, ending: false });
        return send(new W().byte(M.OPEN_OK).u32(peer).u32(id).u32(4 << 20).u32(32768).done());
      }
      case M.REQUEST: {
        const ch = channels.get(r.u32()); const kind = r.text(); const want = r.bool();
        const ok = kind === 'exec' && r.text() === 'bromure-fatclient/1 control';
        if (want && ch) send(new W().byte(ok ? M.SUCCESS : M.FAILURE).u32(ch.peer).done());
        return;
      }
      case M.DATA: { const ch = channels.get(r.u32()); if (ch) channelData(ch, r.string()); return; }
      case M.WINDOW_ADJUST: { const ch = channels.get(r.u32()); if (ch) { ch.window += r.u32(); flush(ch); } return; }
      case M.EOF: return;
      case M.CLOSE: {
        const id = r.u32(); const ch = channels.get(id);
        if (ch) { subscribers.delete(ch); if (!ch.closed) { send(new W().byte(M.CLOSE).u32(ch.peer).done()); ch.closed = true; } channels.delete(id); }
        return;
      }
    }
  }

  sock.on('data', d => {
    inbuf = Buffer.concat([inbuf, d]);
    if (!clientVersion) {
      const nl = inbuf.indexOf(10);
      if (nl < 0) return;
      clientVersion = inbuf.subarray(0, nl).toString('utf8').replace(/\r$/, '');
      inbuf = inbuf.subarray(nl + 1);
    }
    while (inbuf.length >= 4) {
      const len = inbuf.readUInt32BE(0);
      const total = 4 + len + (inn ? 16 : 0);
      if (inbuf.length < total) return;
      let body;
      if (inn) {
        const d = crypto.createDecipheriv(inn.alg, inn.key, inn.iv); d.setAAD(inbuf.subarray(0, 4));
        d.setAuthTag(inbuf.subarray(4 + len, total));
        body = Buffer.concat([d.update(inbuf.subarray(4, 4 + len)), d.final()]);
        bump(inn.iv);
      } else body = inbuf.subarray(4, total);
      inbuf = inbuf.subarray(total);
      const pad = body[0];
      const payload = body.subarray(1, body.length - pad);
      if (payload.length) dispatch(Buffer.from(payload));
    }
  });
  sock.on('error', () => {});
  sock.on('close', () => { for (const ch of channels.values()) subscribers.delete(ch); });
  sock.write(SERVER_VERSION + '\r\n');
  kexinit();
}).listen(PORT, '127.0.0.1', () => log(`SSH on 127.0.0.1:${PORT}`));

http.createServer((req, res) => {
  let b = '';
  req.on('data', d => b += d);
  req.on('end', () => {
    res.setHeader('content-type', 'application/json');
    if (req.method === 'POST' && req.url === '/mode') { mode = { ...mode, ...JSON.parse(b || '{}') }; log('mode', mode); return res.end(JSON.stringify(mode)); }
    if (req.url === '/stats') { const o = Object.fromEntries(stats); stats.clear(); return res.end(JSON.stringify(o)); }
    if (req.url === '/sink' && req.method === 'POST') { Object.assign(sink, JSON.parse(b || '{}')); return res.end(JSON.stringify(sink)); }
    if (req.url === '/sink') return res.end(JSON.stringify({ ...sink, workspace: sinkWS?.id, files: Object.fromEntries(sinkFiles) }));
    // --keys: the workspaces, a live session of the first, what each holds
    // (no secret: only hashes are kept), and how many calls came.
    if (req.url === '/keys') return res.end(JSON.stringify({
      workspaces: workspaces.map(w => ({ id: w.id, name: w.name, keys: keysOf.get(w.id).map(publicKey), restart: !!restartOf.get(w.id) })),
      session: sessions.find(x => x.profileID === workspaces[0].id && !x.endedAt)?.id, calls: keyCalls,
      stored: JSON.stringify([...keysOf.values()]) }));
    if (req.url === '/chat') {
      const idle = sessions[WORKING];
      return res.end(JSON.stringify({ working: { id: chat.id, title: chat.title }, idle: { id: idle.id, title: idle.title }, transcript }));
    }
    res.statusCode = 404; res.end('{}');
  });
}).listen(PORT + 1, '127.0.0.1');

process.on('exit', () => fs.rmSync(dir, { recursive: true, force: true }));
for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => process.exit(0));
