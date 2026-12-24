// The Files pane of a VM that's off, end to end in the desktop app, on this
// system: scripts/sim-host.mjs --off (made-up data, never a real host) and a
// production build in a real window (a shot run: its own throwaway profile).
// It selects the off workspace, opens the pane, checks it's read from the
// disk, previews a file, and drags each hostile name out through the real
// drag bridge (the system drag itself skipped), reporting the name each
// copy got on this system's disk. Save to Downloads opens a system dialog:
// that one is tried by hand (--keep leaves the window open).
//
//   npx vite build --outDir .build-e2e && node electron/build.mjs
//   node scripts/files-off-e2e.mjs --dist .build-e2e [--keep]
import { spawn, execFileSync } from 'node:child_process';
import electron from 'electron';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf('--' + k); return i >= 0 ? args[i + 1] : d; };
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DIST = path.resolve(opt('dist', 'dist'));
const PORT = +opt('port', 2430);
const KEEP = args.includes('--keep');
const STARTED = Date.now() - 1000;
const sleep = ms => new Promise(r => setTimeout(r, ms));

const host = spawn(process.execPath, [path.join(ROOT, 'scripts/sim-host.mjs'), '--port', String(PORT), '--off', '--live', '4', '--archived', '5'],
  { stdio: ['ignore', 'pipe', 'inherit'] });
host.stdout.on('data', () => {});
for (let i = 0; i < 50; i++) { try { await fetch(`http://127.0.0.1:${PORT + 1}/stats`); break; } catch { await sleep(200); } }

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-e2e-'));
const ctlFile = path.join(profile, 'ctl');
fs.writeFileSync(ctlFile, '');
const temp = path.join(profile, 'temp');
fs.mkdirSync(temp);
const env = { ...process.env, BROMURE_SHOT: path.join(profile, 'unused.png'), BROMURE_SHOT_ONSCREEN: '1', BROMURE_SHOT_CTL: ctlFile,
  BROMURE_SHOT_PROFILE: profile, BROMURE_DIST: DIST, BROMURE_QUERY: 'appearance=light', BROMURE_SHOT_DELAY: String(3600e3),
  BROMURE_TEST_HOST: '127.0.0.1', BROMURE_TEST_PORT: String(PORT), BROMURE_TEST_USER: 'sim', BROMURE_W: '1320', BROMURE_H: '900',
  // The drag copies land here on Windows and Linux, so they can be listed
  // (macOS ignores it: its own per-user temp folder, read below).
  TMPDIR: temp, TEMP: temp, TMP: temp };
const app = spawn(electron, ['.'], { env, cwd: ROOT, stdio: ['ignore', 'pipe', 'pipe'] });
const results = [];
app.stdout.on('data', d => { for (const l of String(d).split('\n')) if (l.startsWith('ctl ')) results.push(JSON.parse(l.slice(4))); });
app.stderr.on('data', () => {});
const ask = async c => { const n = results.length; fs.appendFileSync(ctlFile, c + '\n'); for (let i = 0; i < 60 && results.length === n; i++) await sleep(100); return results[n]; };
const js = code => ask('js ' + code.replace(/\n/g, ' '));
const done = async code => {
  if (KEEP) {
    // Left open for the hand test: everything goes once the window is closed.
    console.log('--keep: the window stays open; close it to end the run.');
    await new Promise(r => app.once('exit', r));
  } else {
    fs.appendFileSync(ctlFile, 'quit\n');
    await new Promise(r => { app.once('exit', r); setTimeout(() => { app.kill(); r(); }, 8000); });
  }
  fs.rmSync(profile, { recursive: true, force: true });
  host.kill();
  process.exit(code);
};

const report = [];
const check = (name, ok, detail = '') => { report.push(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? ': ' + detail : ''}`); return ok; };
try {
  let id = null;
  for (let i = 0; i < 60 && !id; i++) {
    id = await js("(() => { const h = window.__bromure?.files?.host ?? null; const ws = h?.state?.workspaces?.find(w => w.state === 'off'); return ws ? ws.id : null; })()");
    if (!id) await sleep(500);
  }
  if (!check('connected, a workspace is off', !!id)) throw new Error('never connected');
  await js(`(() => { window.__bromure.select({ kind: 'workspace', workspaceID: ${JSON.stringify(id)}, windowIndex: 1 }); window.dispatchEvent(new CustomEvent('bromure:open', { detail: { what: 'toggle-files', open: true } })); return 1; })()`);
  let names = [];
  for (let i = 0; i < 40 && !names.length; i++) {
    names = await js("[...document.querySelectorAll('.fp-row')].map(r => r.textContent.trim())") ?? [];
    if (!names.length) await sleep(250);
  }
  const line = await js("document.querySelector('.fp-offline')?.textContent ?? null");
  const tip = await js("document.querySelector('.fp-offline')?.title ?? null");
  check('the off line shows', line === 'VM off: files read from its disk', String(line));
  check('its tooltip', tip === 'Changed files aren\'t marked, and nothing can be added, until the VM is on.', String(tip));
  check('listed from its disk, .git hidden', names.length >= 8 && !names.includes('.git'), names.join(' | '));
  check('nothing can be dropped in', await js('window.__bromure.files.canReceive') === false);

  await js("(() => { window.__bromure.files.select('README.md'); return 1; })()");
  let text = null;
  for (let i = 0; i < 40 && !text; i++) { text = await js("document.querySelector('.fp-detail-body')?.innerText?.trim() || null"); if (!text || text === '') await sleep(250); }
  check('a file previews with read', /Read from the disk of a VM that's off/.test(String(text)), String(text).slice(0, 60));

  // Drag out each name through the real bridge; the system drag is skipped.
  const hostile = ['notes:v2.txt', 'draft.', 'CON', 'con.txt', 'Readme.MD', 'README.md', 'a<b>|?*.md'];
  const got = await js(`(async () => {
    const b = window.bromureElectron?.dragOut;
    if (!b) return 'no drag bridge';
    const m = window.__bromure.files, out = {};
    for (const n of ${JSON.stringify(hostile)}) {
      let err = null;
      await m.dragOut(n, { ...b, start: async () => {} }, () => false);
      if (m.loadError) { err = m.loadError; m.loadError = null; }
      out[n] = err;
    }
    return out;
  })()`);
  await sleep(500);
  const copies = [];
  const tempRoot = process.platform === 'darwin' ? execFileSync('getconf', ['DARWIN_USER_TEMP_DIR'], { encoding: 'utf8' }).trim() : temp;
  for (const d of fs.readdirSync(tempRoot).filter(n => n.startsWith('bromure-drag-') && fs.statSync(path.join(tempRoot, n)).mtimeMs >= STARTED)) {
    for (const f of fs.readdirSync(path.join(tempRoot, d))) {
      const body = fs.readFileSync(path.join(tempRoot, d, f), 'utf8');
      copies.push({ name: f, body: body.split('\n')[0] });
    }
  }
  const errors = typeof got === 'object' && got ? Object.entries(got).filter(([, e]) => e) : [['bridge', String(got)]];
  check('every drag copied without an error', errors.length === 0, errors.map(([n, e]) => `${n} → ${e}`).join('; '));
  check(`a copy each (${process.platform})`, copies.length === hostile.length, copies.map(c => `"${c.name}" ← ${c.body}`).join(' | '));
  if (process.platform === 'win32') {
    const want = ['notes_v2.txt', 'draft', '_CON', '_con.txt', 'Readme.MD', 'README.md', 'a_b____.md'];
    check('names as Windows stores them', want.every(w => copies.some(c => c.name === w)), copies.map(c => c.name).join(', '));
    check('each copy holds its own file', copies.every(c => c.body.startsWith('# ')));
  }
} catch (e) {
  check('ran', false, String(e?.message ?? e));
}
console.log(`files-off e2e on ${process.platform} ${os.release()}:\n` + report.join('\n'));
await done(report.some(r => r.startsWith('FAIL')) ? 1 : 0);
