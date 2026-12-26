// Large uploads, end to end in the desktop app on this system: a sparse file
// larger than this computer's memory, dropped on the Files pane of
// scripts/sim-host.mjs --sink (made-up data, never a real host; it throws the
// bytes away and keeps the sizes). A production build in a real window (a
// shot run with its own throwaway profile). Measures the renderer's and the
// main process's memory and the renderer's long tasks while it copies, loses
// a few answers on the way (each piece must be sent again and land once),
// stops a second copy part-way (its .part must go), and drops 30 small files
// (two at a time).
//
//   npx vite build --outDir .build-e2e && node electron/build.mjs
//   node scripts/large-upload-e2e.mjs --dist .build-e2e [--gb 56] [--out <dir>]
import { spawn } from 'node:child_process';
import electron from 'electron';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf('--' + k); return i >= 0 ? args[i + 1] : d; };
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DIST = path.resolve(opt('dist', 'dist'));
const PORT = +opt('port', 2450);
const RAM = os.totalmem();
const GB = +opt('gb', Math.ceil(RAM / 2 ** 30) + 8);
const OUT = path.resolve(opt('out', fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-upload-'))));
const sleep = ms => new Promise(r => setTimeout(r, ms));
const sim = (p, body) => fetch(`http://127.0.0.1:${PORT + 1}${p}`, body ? { method: 'POST', body: JSON.stringify(body) } : {}).then(r => r.json());

// The files: sparse (no disk used), read back as zeros.
fs.mkdirSync(OUT, { recursive: true });
const big = path.join(OUT, `big-${GB}GiB.bin`), second = path.join(OUT, 'second-4GiB.bin');
for (const [p, n] of [[big, GB * 2 ** 30], [second, 4 * 2 ** 30]]) { const fd = fs.openSync(p, 'w'); fs.ftruncateSync(fd, n); fs.closeSync(fd); }
const small = Array.from({ length: 30 }, (_, i) => path.join(OUT, `small-${String(i).padStart(2, '0')}.bin`));
for (const p of small) fs.writeFileSync(p, Buffer.alloc(3 << 20, 7));

const host = spawn(process.execPath, [path.join(ROOT, 'scripts/sim-host.mjs'), '--port', String(PORT), '--sink', '--live', '3', '--archived', '5'],
  { stdio: ['ignore', 'pipe', 'inherit'] });
host.stdout.on('data', () => {});
for (let i = 0; i < 50; i++) { try { await sim('/sink'); break; } catch { await sleep(200); } }

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-e2e-'));
const ctlFile = path.join(profile, 'ctl');
fs.writeFileSync(ctlFile, '');
const env = { ...process.env, BROMURE_SHOT: path.join(profile, 'unused.png'), BROMURE_SHOT_ONSCREEN: '1', BROMURE_SHOT_CTL: ctlFile,
  BROMURE_SHOT_PROFILE: profile, BROMURE_DIST: DIST, BROMURE_QUERY: 'appearance=light', BROMURE_SHOT_DELAY: String(24 * 3600e3),
  BROMURE_TEST_HOST: '127.0.0.1', BROMURE_TEST_PORT: String(PORT), BROMURE_TEST_USER: 'sim', BROMURE_W: '1200', BROMURE_H: '800' };
const app = spawn(electron, ['.'], { env, cwd: ROOT, stdio: ['ignore', 'pipe', 'pipe'] });
const results = [];
app.stdout.on('data', d => { for (const l of String(d).split('\n')) if (l.startsWith('ctl ')) results.push(JSON.parse(l.slice(4))); });
app.stderr.on('data', () => {});
const ask = async (c, wait = 15) => { const n = results.length; fs.appendFileSync(ctlFile, c + '\n'); for (let i = 0; i < wait * 10 && results.length === n; i++) await sleep(100); return results[n]; };
const js = (code, wait) => ask('js ' + code.replace(/\n/g, ' '), wait);

const report = [];
const check = (name, ok, detail = '') => { report.push(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? ': ' + String(detail).slice(0, 400) : ''}`); return ok; };
const mb = kb => Math.round(kb / 1024);
const memory = async () => {
  const m = await ask('metrics');
  const of = t => (Array.isArray(m) ? m.filter(x => x.type === t) : []);
  return { main: Math.max(0, ...of('Browser').map(x => x.kb)), renderer: Math.max(0, ...of('Tab').map(x => x.kb)) };
};
const pick = async (files, multiple = false) => {
  await js(`(() => { let i = document.querySelector('#e2e-file'); if (!i) { i = document.createElement('input'); i.type = 'file'; i.id = 'e2e-file'; i.style.display = 'none'; document.body.append(i); } i.multiple = ${multiple}; return 1; })()`);
  if (files.length === 1) return ask(`files #e2e-file ${files[0]}`);
  // DOM.setFileInputFiles takes the list; the ctl line passes one path, so
  // the files go one input each, then are joined.
  const out = [];
  for (let k = 0; k < files.length; k++) {
    await js(`(() => { const i = document.createElement('input'); i.type = 'file'; i.id = 'e2e-f${k}'; i.style.display = 'none'; document.body.append(i); return 1; })()`);
    out.push(await ask(`files #e2e-f${k} ${files[k]}`));
  }
  return out;
};

try {
  const { workspace: WS } = await sim('/sink');
  let connected = false;
  for (let i = 0; i < 60 && !connected; i++) {
    connected = !!await js(`(() => { window.__bromure?.select?.({ kind: 'workspace', workspaceID: ${JSON.stringify(WS)}, windowIndex: 1 }); window.dispatchEvent(new CustomEvent('bromure:open', { detail: { what: 'toggle-files', open: true } })); const f = window.__bromure?.files; return f && f.host.status === 'connected' && f.root ? true : null; })()`);
    if (!connected) await sleep(1000);
  }
  if (!check('connected; the Files pane shows the sink workspace', connected)) throw new Error('never connected');
  const before = await memory();

  // Long tasks of the renderer from here on.
  await js(`(() => { const lt = window.__lt = { n: 0, over50: 0, max: 0, list: [] }; new PerformanceObserver(l => { for (const e of l.getEntries()) { lt.n++; if (e.duration > 50) { lt.over50++; lt.list.push(Math.round(e.duration)); } lt.max = Math.max(lt.max, e.duration); } }).observe({ type: 'longtask' }); return 1; })()`);

  // The observer itself: a 120 ms task must show, then the count starts over.
  await js('(() => { const t = performance.now(); while (performance.now() - t < 120) {} return 1; })()');
  await sleep(500);
  const selfTest = await js('(() => { const lt = window.__lt; const seen = lt.over50; lt.n = 0; lt.over50 = 0; lt.max = 0; lt.list = []; return seen; })()');
  check('the long-task observer sees a 120 ms task', selfTest >= 1, selfTest);

  // The encoder: this engine's own, or (an engine without it: a browser) the
  // worker, which must load under the app's policy and keep the thread free.
  const native = await js('typeof Uint8Array.prototype.toBase64 === "function"');
  report.push(`INFO  base64 here: ${native ? "the engine's own Uint8Array.prototype.toBase64" : 'the worker'}`);
  const workerFile = fs.readdirSync(path.join(DIST, 'assets')).find(f => /^b64Worker-.*\.js$/.test(f));
  const w = await js(`(async () => {
    const w = new Worker(new URL('assets/${workerFile}', location.href), { type: 'module' });
    const b = new Uint8Array(6 << 20).map((_, i) => i * 31);
    const lt0 = window.__lt.over50;
    const t = performance.now();
    const data = await new Promise((ok, no) => { w.onmessage = e => ok(e.data.data); w.onerror = e => no(String(e.message ?? e)); w.postMessage({ id: 1, bytes: b }); });
    const ms = performance.now() - t;
    w.terminate();
    await new Promise(r => setTimeout(r, 200));
    return { ms: Math.round(ms), length: data.length, right: data.slice(0, 16) === btoa(String.fromCharCode(...b.subarray(0, 12))), stalls: window.__lt.over50 - lt0 };
  })()`, 30);
  check('the base64 worker loads under the app\'s policy, encodes 6 MB right, off the thread', w?.right === true && w.length === 8388608 && w.stalls === 0, JSON.stringify(w));

  await pick([big]);
  const size = await js(`(() => { const f = document.querySelector('#e2e-file').files[0]; window.__job = window.__bromure.files.receive([{ name: f.name, isDir: false, file: f }])[0]; return f.size; })()`);
  check(`a ${GB} GiB sparse file (this computer has ${(RAM / 2 ** 30).toFixed(0)} GiB) is picked`, size === GB * 2 ** 30, size);
  const t0 = Date.now();
  let peak = { main: 0, renderer: 0 }, lastLog = 0, lost = false, shot = false, snap = null;
  for (;;) {
    snap = await js(`(() => { const s = window.__job.snapshot(); return { ...s, left: window.__job.secondsLeft() }; })()`);
    const m = await memory();
    peak = { main: Math.max(peak.main, m.main), renderer: Math.max(peak.renderer, m.renderer) };
    if (!lost && snap.sent > size * 0.3) { lost = true; await sim('/sink', { lose: 3 }); }
    if (!shot && snap.sent > size * 0.05) { shot = true; await ask(`capture ${path.join(OUT, 'pane-uploading.png')}`); }
    if (Date.now() - lastLog > 30e3) {
      lastLog = Date.now();
      console.log(`[e2e] ${(snap.sent / 2 ** 30).toFixed(1)} of ${GB} GiB, ${snap.phase}, ${((snap.rate ?? 0) / 1e6).toFixed(0)} MB/s, renderer ${mb(m.renderer)} MB, main ${mb(m.main)} MB`);
    }
    if (!['copying', 'waiting', 'queued', 'finishing'].includes(snap.phase)) break;
    await sleep(2000);
  }
  const secs = (Date.now() - t0) / 1000;
  const s = await sim('/sink');
  const landed = Object.entries(s.files).find(([p]) => p.endsWith(path.basename(big)));
  check('the copy finished', snap.phase === 'done', `${snap.phase} ${snap.error ?? ''}`);
  check('it landed whole, under its own name, once', landed?.[1] === size, JSON.stringify(landed));
  check('three lost answers were sent again, each landing once', s.resent >= 3 && landed?.[1] === size, `resent ${s.resent}`);
  check('no .part left', !Object.keys(s.files).some(p => /\.part$/.test(p)), Object.keys(s.files).join(', '));
  check('pieces grew to 6 MB, no more', s.maxPiece === 6 * 2 ** 20, s.maxPiece);
  const lt = await js('window.__lt');
  check(`renderer memory stayed small (${GB} GiB copied)`, peak.renderer < before.renderer + 600 * 1024, `before ${mb(before.renderer)} MB, peak ${mb(peak.renderer)} MB`);
  check('main process memory stayed small', peak.main < before.main + 300 * 1024, `before ${mb(before.main)} MB, peak ${mb(peak.main)} MB`);
  check('no long task over 50 ms in the renderer while copying', lt.over50 === 0,
    `${lt.n} long tasks, ${lt.over50} over 50 ms, longest ${Math.round(lt.max)} ms ${lt.list.slice(0, 20).join(',')}`);
  report.push(`INFO  ${(size / 2 ** 30).toFixed(0)} GiB in ${Math.round(secs)} s: ${(size / secs / 1e6).toFixed(0)} MB/s; ${s.writes} writes`);

  // A second copy, stopped part-way: its .part goes, nothing lands.
  await pick([second]);
  await js(`(() => { const f = document.querySelector('#e2e-file').files[0]; window.__job2 = window.__bromure.files.receive([{ name: f.name, isDir: false, file: f }])[0]; return 1; })()`);
  for (let i = 0; i < 120; i++) { const x = await js('window.__job2.snapshot().sent'); if (x > 2 ** 30) break; await sleep(500); }
  await js('(() => { window.__job2.stop(); return window.__job2.phase; })()');
  await js('window.__job2.done.then(s => s.phase)', 240);
  const s2 = await sim('/sink');
  check('a stopped copy leaves no .part and lands nothing', !Object.keys(s2.files).some(p => /\.part$|second-4GiB/.test(p)), Object.keys(s2.files).join(', '));

  // 30 files at once: two at a time, in drop order.
  await sim('/sink', { slowMs: 150 });
  await pick(small);
  await js(`(() => { const fs = [...Array(30).keys()].map(k => document.querySelector('#e2e-f' + k).files[0]); window.__many = window.__bromure.files.receive(fs.map(f => ({ name: f.name, isDir: false, file: f }))); window.__most = 0; window.__order = []; window.__tick = setInterval(() => { const running = window.__many.filter(j => j.phase === 'copying' || j.phase === 'finishing'); window.__most = Math.max(window.__most, running.length); for (const j of running) if (!window.__order.includes(j.name)) window.__order.push(j.name); }, 20); return window.__many.length; })()`);
  await ask(`capture ${path.join(OUT, 'pane-thirty.png')}`);
  await js('Promise.all(window.__many.map(j => j.done)).then(() => { clearInterval(window.__tick); return 1; })', 600);
  const many = await js('({ most: window.__most, order: window.__order, phases: window.__many.map(j => j.phase) })');
  const s3 = await sim('/sink');
  check('30 files: never more than two copying', many.most === 2, `most ${many.most}`);
  check('…in drop order', JSON.stringify(many.order) === JSON.stringify(small.map(p => path.basename(p))), many.order.join(' '));
  check('…all of them landed', small.every(p => s3.files[`/home/user/${path.basename(p)}`] === 3 << 20), many.phases.join(','));
} catch (e) {
  check('ran', false, String(e?.message ?? e));
}
console.log(`large upload e2e on ${process.platform} ${os.release()} (${(RAM / 2 ** 30).toFixed(0)} GiB RAM):\n` + report.join('\n'));
console.log(`pictures in ${OUT}`);
fs.appendFileSync(ctlFile, 'quit\n');
await new Promise(r => { app.once('exit', r); setTimeout(() => { app.kill(); r(); }, 8000); });
fs.rmSync(profile, { recursive: true, force: true });
for (const p of [big, second, ...small]) fs.rmSync(p, { force: true });
host.kill();
process.exit(report.some(r => r.startsWith('FAIL')) ? 1 : 0);
