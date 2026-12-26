// The session keys pill and panel, end to end in the desktop app against
// scripts/sim-host.mjs --keys (made-up data, never a real host): a production
// build in a real window (a shot run with its own throwaway profile). Opens
// the panel with ⌃⌘K (Ctrl+Alt+K off macOS), pastes made-up keys into it
// (Replace, Undo, a kubeconfig's restart, a key it doesn't know, a one-click
// offer, All Settings…), and checks that no pasted secret is ever in the page,
// the window's storage, the console, or the server's stored data. Pictures of
// each screen, light and dark, go in --out.
//
//   npx vite build --outDir .build-e2e && node electron/build.mjs
//   node scripts/session-keys-e2e.mjs --dist .build-e2e [--out <dir>]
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
const PORT = +opt('port', 2460);
const OUT = path.resolve(opt('out', fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-keys-'))));
fs.mkdirSync(OUT, { recursive: true });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const sim = p => fetch(`http://127.0.0.1:${PORT + 1}${p}`).then(r => r.json());

// Made-up secrets, never real ones.
const S = {
  github: 'ghp_' + 'E2eMadeUpToken0000000000000000000001',
  hf: 'hf_' + 'E2eMadeUpHuggingFace0000000002',
  unknown: 'zq81Vn0aPx7Lw2E2eMadeUp0003Zabc',
  kube: 'apiVersion: v1\nclusters:\n- cluster:\n    server: https://k8s.example.test\n  name: c\ncontexts:\n- context: {cluster: c, user: u}\n  name: staging\ncurrent-context: staging\nusers:\n- name: u\n  user: {token: E2eMadeUpKubeToken0004}\n',
};
const SECRETS = [S.github, S.hf, S.unknown, 'E2eMadeUpKubeToken0004'];

const host = spawn(process.execPath, [path.join(ROOT, 'scripts/sim-host.mjs'), '--port', String(PORT), '--keys', '--live', '6', '--archived', '5'],
  { stdio: ['ignore', 'pipe', 'pipe'] });
let simLog = '';
host.stdout.on('data', d => { simLog += d; });
host.stderr.on('data', d => { simLog += d; });
for (let i = 0; i < 50; i++) { try { await sim('/keys'); break; } catch { await sleep(200); } }

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-e2e-'));
const ctlFile = path.join(profile, 'ctl');
fs.writeFileSync(ctlFile, '');
const env = { ...process.env, BROMURE_SHOT: path.join(profile, 'unused.png'), BROMURE_SHOT_ONSCREEN: '1', BROMURE_SHOT_CTL: ctlFile,
  BROMURE_SHOT_PROFILE: profile, BROMURE_DIST: DIST, BROMURE_QUERY: 'appearance=light', BROMURE_SHOT_DELAY: String(24 * 3600e3),
  BROMURE_TEST_HOST: '127.0.0.1', BROMURE_TEST_PORT: String(PORT), BROMURE_TEST_USER: 'sim', BROMURE_W: '1100', BROMURE_H: '720' };
const app = spawn(electron, ['.'], { env, cwd: ROOT, stdio: ['ignore', 'pipe', 'pipe'] });
const results = [];
let appLog = '';
let pending = '';
app.stdout.on('data', d => {
  appLog += d; pending += d;
  const lines = pending.split('\n'); pending = lines.pop();
  for (const l of lines) if (l.startsWith('ctl ')) { try { results.push(JSON.parse(l.slice(4))); } catch { results.push(null); } }
});
app.stderr.on('data', d => { appLog += d; });
const ask = async (c, wait = 15) => { const n = results.length; fs.appendFileSync(ctlFile, c + '\n'); for (let i = 0; i < wait * 10 && results.length === n; i++) await sleep(100); return results[n]; };
const js = (code, wait) => ask('js ' + code.replace(/\n/g, ' '), wait);
const report = [];
const check = (name, ok, detail = '') => { report.push(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail !== '' ? ': ' + String(typeof detail === 'string' ? detail : JSON.stringify(detail)).slice(0, 300) : ''}`); return ok; };
const until = async (code, secs = 10) => { for (let i = 0; i < secs * 5; i++) { const v = await js(code); if (v) return v; await sleep(200); } return null; };
const capture = name => ask(`capture ${path.join(OUT, name)}`);

const paste = text => js(`(() => { const i = document.querySelector('.sk-field input'); if (!i) return 'no field'; i.focus();
  const dt = new DataTransfer(); dt.setData('text/plain', ${JSON.stringify(text)});
  i.dispatchEvent(new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true })); return i.value === '' ? 'empty' : 'FILLED'; })()`);
const click = (sel, text) => js(`(() => { const b = [...document.querySelectorAll(${JSON.stringify(sel)})].find(x => ${text ? `x.textContent.includes(${JSON.stringify(text)})` : 'true'}); if (!b) return false; b.click(); return true; })()`);
const setInput = (sel, v) => js(`(() => { const i = document.querySelector(${JSON.stringify(sel)}); const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set; set.call(i, ${JSON.stringify(v)}); i.dispatchEvent(new Event('input', { bubbles: true })); return i.value; })()`);
const pillCount = () => js(`document.querySelector('.sk-pill .sk-count')?.textContent ?? null`);
const rows = () => js(`[...document.querySelectorAll('.sk-row .sk-title')].map(x => x.textContent)`);

try {
  const info = await sim('/keys');
  const WS = info.workspaces[0];
  // The console, from the start: nothing pasted may ever reach it.
  let connected = false;
  for (let i = 0; i < 60 && !connected; i++) {
    connected = !!await js(`(() => { window.__bromure?.select?.({ kind: 'session', sessionID: ${JSON.stringify(info.session)} }); return document.querySelector('.sk-pill') ? true : null; })()`);
    if (!connected) await sleep(1000);
  }
  if (!check('connected; the session shows its keys pill', connected)) throw new Error('no pill');
  await js(`(() => { const seen = window.__consoleSeen = []; for (const k of ['log', 'info', 'warn', 'error', 'debug']) { const o = console[k].bind(console); console[k] = (...a) => { try { seen.push(a.map(x => x instanceof Error ? x.message + ' ' + x.stack : typeof x === 'string' ? x : JSON.stringify(x)).join(' ')); } catch {} o(...a); }; } return 1; })()`);
  check('the pill: the number of keys and up to 3 icons', await pillCount() === '4' && await js(`document.querySelectorAll('.sk-pill .sk-stack .sk-tile').length`) === 3, await pillCount());

  const gets0 = (await sim('/keys')).calls.GET ?? 0;
  await sleep(12_000);
  const gets1 = (await sim('/keys')).calls.GET ?? 0;
  check('no polling: nothing asked in 12 s with the panel closed', gets1 === gets0, `${gets0} → ${gets1}`);

  // ⌃⌘K: the panel, its paste field focused.
  const mac = process.platform === 'darwin';
  await js(`(() => { window.dispatchEvent(new KeyboardEvent('keydown', { key: 'k', code: 'KeyK', metaKey: ${mac}, ctrlKey: true, altKey: ${!mac}, bubbles: true })); return 1; })()`);
  const opened = await until(`document.activeElement?.closest?.('.sk-field') ? true : null`);
  check(`${mac ? '⌃⌘K' : 'Ctrl+Alt+K'} opens the panel with its paste field focused`, !!opened);
  check('it was read again on opening (not polled)', ((await sim('/keys')).calls.GET ?? 0) === gets1 + 1, (await sim('/keys')).calls);
  check('its rows and one-click offers', JSON.stringify(await rows()) === JSON.stringify(['GitHub', 'AWS', 'Postgres, staging', 'NPM_TOKEN'])
    && await js(`[...document.querySelectorAll('.sk-chip b')].map(x => x.textContent).join(',')`) === 'Linear,DigitalOcean', await rows());
  check('"Asks first" on AWS only', await js(`(() => { const r = [...document.querySelectorAll('.sk-row')]; return r[1].textContent.includes('Asks first') && !r[0].textContent.includes('Asks first'); })()`));
  await sleep(300);
  await capture('main-light.png');

  // A GitHub token while one is there: Replace?, no Undo after.
  check('a paste never lands in the field', await paste(S.github) === 'empty');
  check('one there with another value: "Replace GitHub? This workspace has another one."', !!await until(`document.querySelector('.sk-notice')?.textContent.includes('Replace GitHub? This workspace has another one.') || null`));
  await sleep(200);
  await capture('replace-light.png');
  await click('.sk-notice .sk-btn', 'Replace');
  check('replaced: "Added GitHub", no Undo', !!await until(`(document.querySelector('.sk-notice')?.textContent === 'Added GitHub' && !document.querySelector('.sk-notice .sk-btn')) || null`),
    await js(`document.querySelector('.sk-notice')?.textContent ?? ''`));

  // A Hugging Face token: added at once, with Undo; Undo takes it away.
  await paste(S.hf);
  check('a recognised key is added at once: "Added Hugging Face" with Undo', !!await until(`(document.querySelector('.sk-notice')?.textContent.startsWith('Added Hugging Face') && [...document.querySelectorAll('.sk-notice .sk-btn')].some(b => b.textContent === 'Undo')) || null`),
    await js(`document.querySelector('.sk-notice')?.textContent ?? ''`));
  check('…the pill counts it', await pillCount() === '5');
  await click('.sk-notice .sk-btn', 'Undo');
  check('Undo removes it', !!await until(`(document.querySelector('.sk-pill .sk-count')?.textContent === '4' && ![...document.querySelectorAll('.sk-row .sk-title')].some(x => x.textContent === 'Hugging Face')) || null`));

  // A kubeconfig while it runs: restart banner, a dot on the pill; Later keeps the dot.
  await paste(S.kube);
  check('a kubeconfig is added: "Restart the workspace to use the new key" with Later / Restart Now', !!await until(`(document.querySelector('.sk-restart')?.textContent.includes('Restart the workspace to use the new key') && document.querySelector('.sk-restart')?.textContent.includes('Restart Now')) || null`),
    await js(`document.querySelector('.sk-restart')?.textContent ?? document.querySelector('.sk-notice')?.textContent ?? ''`));
  check('…and a dot on the pill', await js(`!!document.querySelector('.sk-pill .sk-dot')`));
  await sleep(300);
  await capture('restart-light.png');
  await click('.sk-restart .sk-btn', 'Later');
  check('Later: the banner goes, the dot stays', await js(`!document.querySelector('.sk-restart') && !!document.querySelector('.sk-pill .sk-dot')`));
  // Reopened, it doesn't ask again.
  await click('.sk-pill'); await until(`!document.querySelector('.sk-panel') || null`);
  await click('.sk-pill'); await until(`document.querySelector('.sk-panel') ? true : null`);
  check('…and closing and reopening the panel doesn\'t bring it back', await js(`!!document.querySelector('.sk-panel') && !document.querySelector('.sk-restart') && !!document.querySelector('.sk-pill .sk-dot')`));

  // A key it doesn't know: where is it used?
  await paste(S.unknown);
  check('an unknown key: "Which website is this key for?", its website field focused', !!await until(`(document.querySelector('.sk-unknown-title')?.textContent === 'Which website is this key for?' && document.activeElement?.placeholder === 'api.example.com') || null`),
    await js(`document.querySelector('.sk-unknown')?.textContent ?? ''`));
  await setInput('.sk-unknown input[placeholder="api.example.com"]', 'api.example.com');
  await setInput('.sk-unknown input[placeholder^="Variable"]', 'EXAMPLE_API_KEY');
  await sleep(300);
  await capture('unknown-light.png');
  // Return in the field saves it, as Add Key does.
  await js(`(() => { document.querySelector('.sk-unknown input[placeholder="api.example.com"]').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); return 1; })()`);
  check('…Return saves it for that website', !!await until(`(!document.querySelector('.sk-unknown') && [...document.querySelectorAll('.sk-row')].some(r => r.textContent.includes('EXAMPLE_API_KEY')) && document.querySelector('.sk-notice')?.textContent.startsWith('Added EXAMPLE_API_KEY')) || null`));

  // One click: Linear from Frontend.
  await click('.sk-chip', 'Linear');
  check('an offer is added in one click', !!await until(`([...document.querySelectorAll('.sk-row .sk-title')].some(x => x.textContent === 'Linear') && document.querySelector('.sk-notice')?.textContent.startsWith('Added Linear')) || null`));
  const server = await sim('/keys');
  check('the server has them all', ['GitHub', 'AWS', 'Postgres, staging', 'NPM_TOKEN', 'Kubernetes, staging', 'EXAMPLE_API_KEY', 'Linear'].every(t => server.workspaces[0].keys.some(k => k.title === t)),
    server.workspaces[0].keys.map(k => k.title));

  // Remove on a row's menu.
  await js(`(() => { const r = [...document.querySelectorAll('.sk-row')].find(x => x.textContent.includes('EXAMPLE_API_KEY')); r.querySelector('.sk-more').click(); return 1; })()`);
  await sleep(200);
  await js(`(() => { const m = [...document.querySelectorAll('.menu-item')].find(x => x.textContent === 'Remove'); m?.dispatchEvent(new MouseEvent('mouseup', { bubbles: true })); return !!m; })()`);
  check('Remove on a row\'s menu: "Removed EXAMPLE_API_KEY", the panel stays open', !!await until(`(!!document.querySelector('.sk-panel') && ![...document.querySelectorAll('.sk-row')].some(x => x.textContent.includes('EXAMPLE_API_KEY')) && document.querySelector('.sk-notice')?.textContent === 'Removed EXAMPLE_API_KEY') || null`));

  // No secret anywhere.
  const inPage = await js(`(() => { const all = document.documentElement.outerHTML + [...document.querySelectorAll('input')].map(i => i.value).join(' ') + JSON.stringify({ ...localStorage }) + JSON.stringify({ ...sessionStorage }) + window.__consoleSeen.join(' ');
    return ${JSON.stringify(SECRETS)}.map(s => all.includes(s)); })()`);
  const stored = (await sim('/keys')).stored;
  for (const [i, sec] of SECRETS.entries()) check(`made-up secret ${i + 1}: not in the page, its fields, the window's storage, the console, the app's output or the server's stored data`,
    Array.isArray(inPage) && !inPage[i] && !stored.includes(sec) && !appLog.includes(sec) && !simLog.includes(sec), JSON.stringify(inPage));

  // Dark.
  await js(`(() => { document.documentElement.dataset.theme = 'dark'; return 1; })()`);
  await sleep(400);
  await capture('main-dark.png');
  await js(`(() => { document.documentElement.dataset.theme = 'light'; return 1; })()`);

  // All Settings… opens the workspace's editor on Credentials.
  // (sim-host has no workspace settings to load: what's asked for is checked.)
  await js(`(() => { window.__opened = []; window.addEventListener('bromure:open', e => window.__opened.push(e.detail)); return 1; })()`);
  await click('.sk-foot .sk-link', 'All Settings');
  const ed = await until(`(() => { const d = window.__opened.find(x => x.what === 'settings'); return !document.querySelector('.sk-panel') && d && d.profileID === ${JSON.stringify(WS.id)} && d.category === 'credentials' && /Settings/.test(document.body.innerText) ? true : null; })()`);
  check('All Settings… closes the panel and opens the workspace editor on Credentials', !!ed);
  await sleep(500);
  await capture('all-settings.png');
} catch (e) {
  report.push(`FAIL  ${e?.message ?? e}`);
} finally {
  try { await ask('quit', 5); } catch {}
  app.kill(); host.kill();
  fs.rmSync(profile, { recursive: true, force: true });
}
console.log(report.join('\n'));
console.log(`pictures in ${OUT}`);
process.exit(report.some(l => l.startsWith('FAIL')) ? 1 : 0);
