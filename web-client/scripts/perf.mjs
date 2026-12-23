// What the client costs at rest: CPU of its main, renderer and GPU processes
// (% of one core over 30 s), against scripts/sim-host.mjs — never a real
// host. A production build in a real on-screen window (a shot run with
// BROMURE_SHOT_ONSCREEN: its own throwaway profile, unattended connect).
//
//   npx vite build --outDir .build-perf && node electron/build.mjs
//   node scripts/perf.mjs --dist .build-perf [--only home-quiet,chat-grow] [--secs 30] [--out perf.json]
import { spawn } from 'node:child_process';
import { execFileSync } from 'node:child_process';
import electron from 'electron';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf('--' + k); return i >= 0 ? args[i + 1] : d; };
const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const DIST = path.resolve(opt('dist', 'dist'));
const SECS = +opt('secs', 30);
const SETTLE = +opt('settle', 20);
const PORT = +opt('port', 2420);
const PROFILE = opt('profile') ? path.resolve(opt('profile')) : null;
const ONLY = opt('only') ? new Set(opt('only').split(',')) : null;
const sleep = ms => new Promise(r => setTimeout(r, ms));
const ctl = `http://127.0.0.1:${PORT + 1}`;
const sim = async (p, body) => (await fetch(ctl + p, body ? { method: 'POST', body: JSON.stringify(body) } : {})).json();

// ── the simulated host ──
const host = spawn(process.execPath, [path.join(ROOT, 'scripts/sim-host.mjs'), '--port', String(PORT)], { stdio: ['ignore', 'pipe', 'inherit'] });
host.stdout.on('data', d => process.stderr.write(d));
for (let i = 0; i < 50; i++) { try { await sim('/stats'); break; } catch { await sleep(200); } }
process.on('exit', () => host.kill());
process.on('uncaughtException', e => { console.error(e); host.kill(); process.exit(1); });
process.on('unhandledRejection', e => { console.error(e); host.kill(); process.exit(1); });
const chats = await sim('/chat');

// ── CPU of one app's processes ──
function cpuTimes(rootPID) {
  const rows = execFileSync('ps', ['-A', '-o', 'pid=,ppid=,time=,command='], { encoding: 'utf8', maxBuffer: 16 << 20 })
    .split('\n').map(l => /^\s*(\d+)\s+(\d+)\s+(\S+)\s+(.*)$/.exec(l)).filter(Boolean)
    .map(m => ({ pid: +m[1], ppid: +m[2], secs: seconds(m[3]), cmd: m[4] }));
  const mine = new Set([rootPID]);
  for (let grew = true; grew;) { grew = false; for (const r of rows) if (mine.has(r.ppid) && !mine.has(r.pid)) { mine.add(r.pid); grew = true; } }
  const out = { main: 0, renderer: 0, gpu: 0, other: 0 };
  for (const r of rows) if (mine.has(r.pid)) {
    const k = r.pid === rootPID ? 'main' : /--type=renderer/.test(r.cmd) ? 'renderer' : /--type=gpu-process/.test(r.cmd) ? 'gpu' : 'other';
    out[k] += r.secs;
  }
  return out;
}
function seconds(t) {
  const [d, rest] = t.includes('-') ? t.split('-') : [0, t];
  return +d * 86400 + rest.split(':').reduce((a, x) => a * 60 + +x, 0);
}
async function measure(pid) {
  await sim('/stats');
  const a = cpuTimes(pid), t0 = Date.now();
  await sleep(SECS * 1000);
  const b = cpuTimes(pid), dt = (Date.now() - t0) / 1000;
  const pct = k => Math.round((b[k] - a[k]) / dt * 1000) / 10;
  const r = { main: pct('main'), renderer: pct('renderer'), gpu: pct('gpu'), other: pct('other') };
  r.total = Math.round((r.main + r.renderer + r.gpu + r.other) * 10) / 10;
  r.traffic = await sim('/stats');
  return r;
}

// ── one launch per phase ──
async function launch() {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-perf-'));
  const ctlFile = path.join(profile, 'ctl');
  fs.writeFileSync(ctlFile, '');
  const env = { ...process.env, BROMURE_SHOT: path.join(profile, 'unused.png'), BROMURE_SHOT_ONSCREEN: '1', BROMURE_SHOT_CTL: ctlFile,
    BROMURE_SHOT_PROFILE: profile, BROMURE_DIST: DIST, BROMURE_QUERY: 'appearance=light', BROMURE_SHOT_DELAY: String(3600e3),
    BROMURE_TEST_HOST: '127.0.0.1', BROMURE_TEST_PORT: String(PORT), BROMURE_TEST_USER: 'sim', BROMURE_W: '1320', BROMURE_H: '944' };
  const app = spawn(electron, ['.'], { env, cwd: ROOT, stdio: ['ignore', 'pipe', 'pipe'] });
  const results = [];
  app.stdout.on('data', d => { for (const l of String(d).split('\n')) if (l.startsWith('ctl ')) results.push(JSON.parse(l.slice(4))); });
  app.stderr.on('data', () => {});
  const cmd = async (c, wait = 0) => { fs.appendFileSync(ctlFile, c + '\n'); await sleep(400); if (wait) await sleep(wait); };
  const ask = async c => { const n = results.length; await cmd(c); for (let i = 0; i < 40 && results.length === n; i++) await sleep(100); return results[n]; };
  const js = code => ask('js ' + code.replace(/\n/g, ' '));
  // eslint-disable-next-line prefer-const
  const quit = async () => { await cmd('quit'); await new Promise(r => { app.once('exit', r); setTimeout(() => { app.kill(); r(); }, 8000); }); fs.rmSync(profile, { recursive: true, force: true }); };
  // Connected: the sidebar lists the live sessions.
  let rows = 0;
  // A fresh profile starts with Sessions folded; someone on a busy host
  // keeps it open (and the archive folded).
  const unfold = "(() => { const h = [...document.querySelectorAll('.sb-sh-main')].find(e => /^sessions/i.test(e.querySelector('.sb-sh-title')?.textContent ?? '')); if (h && h.querySelector('.sb-sh-chev') && !document.querySelector('.sb-row')) h.click(); return document.querySelectorAll('.sb-row').length; })()";
  for (let i = 0; i < 60 && rows <= 10; i++) { rows = await js(unfold); if (rows <= 10) await sleep(500); }
  if (rows <= 10) {
    const seen = await js("JSON.stringify({ hash: location.hash, text: document.body.innerText.slice(0, 1200).split(String.fromCharCode(10)).join(' / '), sb: [...new Set([...document.querySelectorAll('[class]')].map(e => String(e.className)).filter(c => c.includes('sb')))].slice(0, 40) })");
    await quit();
    throw new Error(`never connected (sidebar rows: ${rows}): ${seen}`);
  }
  console.error(`[perf] connected, ${rows} sidebar rows`);
  if (opt('pagejs')) await js(opt('pagejs'));
  if (opt('css')) await js(`(() => { const st = document.createElement('style'); st.textContent = ${JSON.stringify(opt('css'))}; document.head.append(st); return 1; })()`);
  return { pid: app.pid, cmd, js, ask, quit };
}
const open = (a, title) => a.js(`(() => { const r = [...document.querySelectorAll('.sb-row')].find(e => e.textContent.includes(${JSON.stringify(title)})); r?.click(); return !!r; })()`);

const PHASES = [
  ['home-quiet', { churn: false, grow: false }, null],
  ['chat-idle', { churn: false, grow: false }, 'idle'],
  ['chat-grow', { churn: false, grow: true }, 'working'],
  ['home-churn', { churn: true, grow: false }, null],
  ['chat-churn-grow', { churn: true, grow: true }, 'working'],
];
const results = {};
for (const [name, mode, chat] of PHASES) {
  const wantHidden = !ONLY || ONLY.has('hidden') || ONLY.has('minimized');
  if (ONLY && !ONLY.has(name) && !(name === 'chat-churn-grow' && wantHidden)) continue;
  await sim('/mode', mode);
  const a = await launch();
  if (chat && !(await open(a, chats[chat].title))) console.error(`[perf] ${name}: no row for the ${chat} chat`);
  await sleep(SETTLE * 1000);
  if (PROFILE && (!ONLY || ONLY.has(name))) {
    console.error(`[perf] ${name}: profiling`, await a.js(`document.visibilityState`));
    await a.cmd(`profile ${SECS} ${path.join(PROFILE, name + '.cpuprofile')}`, SECS * 1000 + 3000);
  } else if (!ONLY || ONLY.has(name)) {
    // Focused, then not (another app in front; the window still on screen).
    for (const [suffix, c] of [['', 'focus'], [' unfocused', 'blur']]) {
      await a.cmd(c, 1500);
      // A window launched from a script can't be put in front of the
      // terminal (that takes the user's Accessibility permission), so
      // "focused" is what focus changes on the page: the decorations move
      // at their focused rates. No blur comes to undo it meanwhile.
      await a.js(`document.documentElement.classList.toggle('unfocused', ${c !== 'focus'} || !document.hasFocus() && ${c !== 'focus'})`);
      const f = await a.js("document.hasFocus() + ' / unfocused class: ' + document.documentElement.classList.contains('unfocused')");
      results[name + suffix] = await measure(a.pid);
      console.error(`[perf] ${name + suffix} (page focused: ${f})`, JSON.stringify(results[name + suffix]));
    }
  }
  if (name === 'chat-churn-grow' && wantHidden) {
    await a.cmd('hide', 5000);
    if (process.env.PERF_WAIT) await sleep(+process.env.PERF_WAIT);
    const seen = async () => JSON.stringify(await a.ask('state')) + ' page ' + await a.js('document.visibilityState');
    console.error('[perf] hidden:', await seen());
    results.hidden = await measure(a.pid); console.error('[perf] hidden', JSON.stringify(results.hidden));
    await a.cmd('show', 3000);
    await a.cmd('minimize', 5000);
    console.error('[perf] minimized:', await seen());
    results.minimized = await measure(a.pid); console.error('[perf] minimized', JSON.stringify(results.minimized));
    await a.cmd('show', 1000);
  }
  await a.quit();
}
await sim('/mode', { churn: false, grow: false });
host.kill();
const table = Object.entries(results).map(([k, r]) => `${k.padEnd(16)} main ${String(r.main).padStart(5)}  renderer ${String(r.renderer).padStart(5)}  gpu ${String(r.gpu).padStart(5)}  other ${String(r.other).padStart(5)}  total ${String(r.total).padStart(5)}`).join('\n');
console.log(table);
if (opt('out')) fs.writeFileSync(opt('out'), JSON.stringify(results, null, 2));
process.exit(0);
