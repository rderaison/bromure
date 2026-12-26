// Electron main process (Linux / Windows). Owns what a page can't do:
// raw TCP sockets for direct `address:port` hosts, bromure.io HTTP without
// CORS, the `bromure-client://` deep link (enrollment), file saves, window controls.
// The renderer is the exact same bundle the hosted app serves.

import {dashboardHash,modRoute} from '../src/app/modLink';
import { app, BrowserWindow, ipcMain, shell, dialog, nativeImage, net as enet, protocol, session } from 'electron';
import net from 'node:net';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';
import { pathToFileURL } from 'node:url';
import { execFile, spawn } from 'node:child_process';
import { setupTunnel, stopTunnel } from './tunnel';
import { setupBrowser, stopBrowser } from './browser';
import { closeGracefully } from './sockClose';
import { documents, heldEvents, resumeTable } from './tcpEvents';
import { acceptedFlow, type AcceptedFlow } from './acceptedFlow';
import { SaveStreams } from './saveStreams';
import { DragFiles, localFileName } from './dragFiles';
import { check as checkUpdate, downloadVerified as downloadUpdate, feedURL, FIRST_CHECK_MS, CHECK_EVERY_MS, type Fetch, type Release } from './updater';
import { sweepDownloads, SWEEP_AFTER_MS } from './updater';

const DIST = process.env.BROMURE_DIST ? path.resolve(process.env.BROMURE_DIST) : path.join(__dirname, '..', 'dist');
// Its own data folder — never "Bromure", which on macOS is the Bromure web
// browser app's support directory (and on Linux/Windows would collide with it
// if both are installed).
app.setName('Bromure Client');
app.setPath('userData', path.join(app.getPath('appData'), 'Bromure Client'));

const SHOT = process.env.BROMURE_SHOT;            // screenshot mode (scripts/shot.mjs)
// Measurement runs (scripts/perf.mjs), a kind of shot run: the window is a
// real one on screen, and BROMURE_SHOT_CTL names a file of commands for it.
const ONSCREEN = !!SHOT && process.env.BROMURE_SHOT_ONSCREEN === '1';

// A closed stdout/stderr (launched from Finder/a desktop entry, or a shot run
// whose parent pipe went away) must never surface as an "Uncaught Exception"
// dialog: logging is best-effort.
for (const s of [process.stdout, process.stderr]) s?.on?.('error', () => {});
const log = (...a: unknown[]) => { try { console.error(...a); } catch {} };
// The dev relay / vite origins are allowed only in dev and screenshot runs.
const DEV_ORIGINS = (process.env.BROMURE_DEV_URL || SHOT)
  ? 'ws://127.0.0.1:5179 http://127.0.0.1:5179 ws://127.0.0.1:5190 http://127.0.0.1:5190' + (process.env.BROMURE_DEV_URL ? ' ws://localhost:5178 http://localhost:5178 ws://127.0.0.1:5178 http://127.0.0.1:5178' : '')
  : '';
let mainWindow: BrowserWindow | null = null;
let pendingDeepLink: string | null = null;

// A second launch hands its argv (a deep link, on Windows/Linux) to the first
// and goes away without opening anything — app.quit() alone is asynchronous,
// so everything below that shows UI or touches the registry checks PRIMARY.
const PRIMARY = !!SHOT || app.requestSingleInstanceLock();
if (!PRIMARY) app.quit();
// Windows: the taskbar button, jump list and notifications are keyed on this id
// (it must match the shortcut an installer creates, or a pinned app gets a
// second taskbar button). Same value as the packager's appBundleId.
const APP_ID = 'io.bromure.client';
if (process.platform === 'win32') app.setAppUserModelId(APP_ID);
// The Start-menu shortcut the installer creates (installer/BromureClient.nsi)
// has to carry the same id, and NSIS can't write that property: stamp it here.
function stampStartMenuShortcut() {
  if (process.platform !== 'win32' || process.defaultApp || SHOT) return;
  const lnk = path.join(app.getPath('appData'), 'Microsoft', 'Windows', 'Start Menu', 'Programs', 'Bromure Client.lnk');
  try {
    const cur = shell.readShortcutLink(lnk);
    // Only the shortcut that starts THIS exe (not one left by another copy).
    if (path.resolve(cur.target).toLowerCase() !== process.execPath.toLowerCase() || cur.appUserModelId === APP_ID) return;
    shell.writeShortcutLink(lnk, 'update', { ...cur, appUserModelId: APP_ID });
  } catch { /* no installer shortcut (zip build), or not writable */ }
}

// Its own URL scheme: `bromure://` belongs to the macOS app / Bromure and must
// never be taken over on a machine that has them.
const SCHEME = 'bromure-client';
// Linux: the app's identity is its .desktop file — Wayland app_id / X11
// WM_CLASS (taskbar icon + grouping), the portals' app id, and the handler
// xdg-open looks up for bromure-client:// links. Same reverse-DNS id as
// APP_ID (package.json "desktopName" says the same; this covers `electron .`).
const DESKTOP_ID = 'io.bromure.client';
if (process.platform === 'linux') app.setDesktopName(DESKTOP_ID + '.desktop');
if (!SHOT && PRIMARY) {
  if (process.platform === 'linux') registerLinuxDesktopEntry();
  // A dev run (`electron .`) registers the Electron binary WITH the app path.
  else if (process.defaultApp && process.argv.length >= 2) app.setAsDefaultProtocolClient(SCHEME, process.execPath, [path.resolve(process.argv[1])]);
  else app.setAsDefaultProtocolClient(SCHEME);
}

// Linux: xdg-open hands bromure-client:// to whichever .desktop file claims
// `x-scheme-handler/bromure-client`. The .deb installs one system-wide; a copy
// run from the tarball / an AppImage writes its own into ~/.local/share (with
// the icon) on launch, pointing at wherever it lives now, and makes itself the
// scheme's default. A dev run (`electron .`) registers nothing.
function registerLinuxDesktopEntry() {
  if (!app.isPackaged) return;
  const file = DESKTOP_ID + '.desktop';
  const dataHome = process.env.XDG_DATA_HOME || path.join(os.homedir(), '.local', 'share');
  const userEntry = path.join(dataHome, 'applications', file);
  const exe = process.env.APPIMAGE || process.execPath;
  const marker = 'X-Bromure-Generated=true';
  try {
    const dataDirs = (process.env.XDG_DATA_DIRS || '/usr/local/share:/usr/share').split(':').filter(Boolean);
    const system = dataDirs.map(d => path.join(d, 'applications', file)).find(f => fs.existsSync(f));
    const read = (f: string) => { try { return fs.readFileSync(f, 'utf8'); } catch { return ''; } };
    if (system && read(system).includes(exe)) {
      // This IS the packaged install: its entry wins — drop one a tarball
      // copy left behind (ours only), which would shadow it.
      if (read(userEntry).includes(marker)) fs.rmSync(userEntry, { force: true });
      return;
    }
    const iconDir = path.join(dataHome, 'icons', 'hicolor', '512x512', 'apps');
    const icon = path.join(iconDir, DESKTOP_ID + '.png');
    const iconSrc = path.join(__dirname, '..', 'build', 'icon.png');
    if (!fs.existsSync(icon)) { fs.mkdirSync(iconDir, { recursive: true }); fs.writeFileSync(icon, fs.readFileSync(iconSrc)); }
    // Desktop Entry Exec quoting: "…" with \ " ` $ escaped (then the string
    // escape doubles the backslashes), and %% for a literal %.
    // A plain path stays unquoted: xdg-open's generic fallback (no desktop
    // environment detected) splits Exec on spaces and ignores quoting.
    const q = (s: string) => /^[\w/.+,:@-]+$/.test(s) ? s : '"' + s.replace(/[\\"`$]/g, m => (m === '\\' ? '\\\\\\' : '\\\\') + m).replace(/%/g, '%%') + '"';
    const entry = linuxDesktopEntry(q(exe) + ' %U', DESKTOP_ID) + marker + '\n';
    if (read(userEntry) !== entry) {
      fs.mkdirSync(path.dirname(userEntry), { recursive: true });
      fs.writeFileSync(userEntry, entry);
      execFile('update-desktop-database', [path.dirname(userEntry)], () => {});
    }
  } catch (e) { log('desktop entry:', e); }
  // xdg-mime default <desktopName> x-scheme-handler/bromure-client
  app.setAsDefaultProtocolClient(SCHEME);
}
function linuxDesktopEntry(exec: string, icon: string) {
  return ['[Desktop Entry]', 'Type=Application', 'Name=Bromure Client',
    'GenericName=Remote Bromure Client', 'Comment=Mirror a remote Bromure Agentic Coding server',
    `Exec=${exec}`, `Icon=${icon}`, 'Terminal=false', 'Categories=Development;',
    `StartupWMClass=${DESKTOP_ID}`, 'StartupNotify=true', 'MimeType=x-scheme-handler/bromure-client;', ''].join('\n');
}
// Screenshot runs are concurrent (several at once): each gets a throwaway
// profile, or they fight over the IndexedDB lock and lose the device key.
// A shot run never outlives its job, whatever happens to the page or its parent.
if (SHOT) {
  const budget = +(process.env.BROMURE_SHOT_DELAY || 4000) + +(process.env.BROMURE_SHOT_AFTER || 1500) + 60000;
  setTimeout(() => { log('shot: timed out'); app.exit(2); }, budget).unref?.();
  process.on('uncaughtException', e => { log('shot:', e); app.exit(3); });
}
// Concurrent shot runs each get their own profile (scripts/shot.mjs creates it
// and deletes it once this process has fully exited — Chromium holds its
// files until then).
const SHOT_PROFILE = SHOT ? (process.env.BROMURE_SHOT_PROFILE || fs.mkdtempSync(path.join(os.tmpdir(), 'bromure-shot-'))) : null;
if (SHOT_PROFILE) app.setPath('userData', SHOT_PROFILE);

protocol.registerSchemesAsPrivileged([{ scheme: 'app', privileges: { standard: true, secure: true, supportFetchAPI: true, corsEnabled: false } }]);

function createWindow(hash = '') {
  const w = new BrowserWindow({
    width: +(process.env.BROMURE_W || 1320), height: +(process.env.BROMURE_H || 944),
    minWidth: 720, minHeight: 480,
    show: !SHOT || ONSCREEN,
    frame: false,                       // the app draws its own titlebar strip
    backgroundColor: '#FCFCFB',
    title: 'Bromure',
    // Window / taskbar icon (scripts/make-icon.cjs). The packaged Windows exe
    // carries the same .ico; this also covers `electron .` and Linux.
    icon: path.join(__dirname, '..', 'build', process.platform === 'win32' ? 'icon.ico' : 'icon.png'),
    webPreferences: {
      // BROMURE_AS_WEB=1 (tests): no bridge — the page runs exactly as the hosted app.
      preload: process.env.BROMURE_AS_WEB ? undefined : path.join(__dirname, 'preload.cjs'),
      contextIsolation: true, sandbox: true, nodeIntegration: false, spellcheck: false,
      offscreen: SHOT && !ONSCREEN ? ({ deviceScaleFactor: +(process.env.BROMURE_SCALE || 2) } as any) : false,
    },
  });
  const query = process.env.BROMURE_QUERY ? '?' + process.env.BROMURE_QUERY : '';
  const devURL = process.env.BROMURE_DEV_URL;
  if (devURL) w.loadURL(devURL + query + hash);
  else w.loadURL('app://bromure/index.html' + query + hash);
  const reportFullscreen = () => w.webContents.send('win:fullscreen',w.isFullScreen());
  w.on('enter-full-screen',reportFullscreen);
  w.on('leave-full-screen',reportFullscreen);
  w.webContents.on('did-finish-load',reportFullscreen);
  w.on('maximize', () => w.webContents.send('win:state', { maximized: true, focused: w.isFocused() }));
  w.on('unmaximize', () => w.webContents.send('win:state', { maximized: false, focused: w.isFocused() }));
  w.on('focus', () => w.webContents.send('win:state', { maximized: w.isMaximized(), focused: true }));
  w.on('blur', () => w.webContents.send('win:state', { maximized: w.isMaximized(), focused: false }));
  // Whether the window can be seen: Chromium doesn't tell the page when its
  // window is hidden or minimised (document.visibilityState stays "visible").
  // The window's own events miss the app being hidden (⌘H), so it's also
  // looked at once a second; the page hears only a change.
  let lastSeen: boolean | null = null;
  const reportSeen = (force = false) => {
    if (w.isDestroyed()) return;
    const seen = w.isVisible() && !w.isMinimized() && !(process.platform === 'darwin' && app.isHidden());
    if (seen === lastSeen && !force) return;
    lastSeen = seen;
    w.webContents.send('win:seen', seen);
  };
  for (const ev of ['show', 'hide', 'minimize', 'restore'] as const) w.on(ev as any, () => reportSeen());
  w.webContents.on('did-finish-load', () => reportSeen(true));
  const seenTimer = setInterval(() => reportSeen(), 1000);
  w.on('closed', () => clearInterval(seenTimer));
  w.webContents.setWindowOpenHandler(({ url }) => { if (/^https?:/.test(url)) shell.openExternal(url); return { action: 'deny' }; });
  w.webContents.on('will-navigate', (e, url) => { if (!url.startsWith('app://') && !(devURL && url.startsWith(devURL))) { e.preventDefault(); if (/^https?:/.test(url)) shell.openExternal(url); } });
  if (ONSCREEN) followShotControl(w);
  else if (SHOT) {
    const delay = +(process.env.BROMURE_SHOT_DELAY || 4000);
    w.webContents.once('did-finish-load', () => setTimeout(async () => {
      const js = process.env.BROMURE_SHOT_JS;
      if (js) { await w.webContents.executeJavaScript(js).catch(e => log(e)); await new Promise(r => setTimeout(r, +(process.env.BROMURE_SHOT_AFTER || 1500))); }
      const img = await w.webContents.capturePage();
      fs.writeFileSync(SHOT, img.toPNG());
      try { console.log('shot', SHOT, img.getSize()); } catch {}
      app.quit();
    }, delay));
    w.webContents.on('console-message', (e: any) => { if ((e?.level === 'error' || e?.level === 'warning')) log('[page]', e.message); });
  }
  return w;
}

/** ONSCREEN runs: each line appended to BROMURE_SHOT_CTL is a command —
 *  hide, minimize, show, quit, `files <selector> <path>`, `metrics`,
 *  `capture <png>`, or
 *  `js <code>` (its result goes to stdout). */
function followShotControl(w: BrowserWindow) {
  const file = process.env.BROMURE_SHOT_CTL;
  if (!file) return;
  let done = 0;
  setInterval(async () => {
    let lines: string[];
    try { lines = fs.readFileSync(file, 'utf8').split('\n').filter(Boolean); } catch { return; }
    for (const cmd of lines.slice(done)) {
      done++;
      if (cmd === 'hide') app.hide?.() ?? w.hide();
      else if (cmd === 'minimize') w.minimize();
      else if (cmd === 'show') { app.show?.(); w.restore(); w.show(); }
      else if (cmd === 'quit') app.quit();
      else if (cmd === 'focus') { app.focus({ steal: true }); w.focus(); }
      else if (cmd === 'blur') w.blur();
      else if (cmd === 'state') console.log('ctl', JSON.stringify({ visible: w.isVisible(), minimized: w.isMinimized(), focused: w.isFocused(), throttling: w.webContents.getBackgroundThrottling(), occluded: (w as any).isOccluded?.() }));
      else if (cmd.startsWith('profile ')) {
        // `profile <seconds> <file>`: the renderer's JS, sampled (DevTools' .cpuprofile).
        const [, secs, out] = cmd.split(' ');
        const dbg = w.webContents.debugger;
        try {
          if (!dbg.isAttached()) dbg.attach('1.3');
          await dbg.sendCommand('Profiler.enable');
          await dbg.sendCommand('Profiler.setSamplingInterval', { interval: 200 });
          await dbg.sendCommand('Profiler.start');
          await new Promise(r => setTimeout(r, +secs * 1000));
          const { profile } = await dbg.sendCommand('Profiler.stop');
          fs.writeFileSync(out, JSON.stringify(profile));
          console.log('ctl', JSON.stringify('profiled'));
        } catch (e) { console.log('ctl', JSON.stringify(String(e))); }
      }
      else if (cmd.startsWith('files ')) {
        // `files <selector> <path>`: a file of this computer's in the page's
        // <input type=file> (as if picked), for upload tests: a File backed
        // by the disk, read as the app reads a dropped one.
        const [, selector, ...rest] = cmd.split(' ');
        const dbg = w.webContents.debugger;
        try {
          if (!dbg.isAttached()) dbg.attach('1.3');
          const { root } = await dbg.sendCommand('DOM.getDocument', { depth: 0 });
          const { nodeId } = await dbg.sendCommand('DOM.querySelector', { nodeId: root.nodeId, selector });
          await dbg.sendCommand('DOM.setFileInputFiles', { nodeId, files: [rest.join(' ')] });
          console.log('ctl', JSON.stringify('files set'));
        } catch (e) { console.log('ctl', JSON.stringify(String(e))); }
      }
      else if (cmd.startsWith('capture ')) {
        // `capture <png>`: the window as it is now.
        try { fs.writeFileSync(cmd.slice(8), (await w.webContents.capturePage()).toPNG()); console.log('ctl', JSON.stringify('captured')); }
        catch (e) { console.log('ctl', JSON.stringify(String(e))); }
      }
      else if (cmd === 'metrics') {
        // Each process's memory (KB), for upload tests.
        console.log('ctl', JSON.stringify(app.getAppMetrics().map(m => ({ type: m.type, pid: m.pid, kb: m.memory.workingSetSize, peakKb: m.memory.peakWorkingSetSize, cpu: m.cpu.percentCPUUsage }))));
      }
      else if (cmd.startsWith('js ')) {
        const r = await w.webContents.executeJavaScript(cmd.slice(3)).catch(e => String(e));
        try { console.log('ctl', JSON.stringify(r ?? null)); } catch {}
      }
    }
  }, 250).unref?.();
}

// ── TCP bridge (direct hosts) ─────────────────────────────────────────────
// The renderer can only reach a host:port the USER approved in a native
// dialog here (persisted) — a compromised page can't turn this into an open
// TCP proxy into the LAN. Sockets belong to the document that opened them
// (documents(): a reload releases the old one's).
const sockets = new Map<number, { s: net.Socket; owner: number }>();
const docs = documents();
let nextSock = 1;
const ALLOWED_FILE = () => path.join(app.getPath('userData'), 'allowed-hosts.json');
function allowedHosts(): Set<string> {
  try { return new Set(JSON.parse(fs.readFileSync(ALLOWED_FILE(), 'utf8'))); } catch { return new Set(); }
}
async function approveHost(e: Electron.IpcMainInvokeEvent, host: string, port: number): Promise<boolean> {
  if (typeof host !== 'string' || !host || host.replace(/\.$/, '').length > 253 || !Number.isInteger(port) || port < 1 || port > 65535) return false;
  if (SHOT) return true;                      // unattended screenshot / smoke runs
  const key = `${host.toLowerCase()}:${port}`;
  const allowed = allowedHosts();
  if (allowed.has(key)) return true;
  const w = BrowserWindow.fromWebContents(e.sender) ?? undefined;
  const r = await dialog.showMessageBox(w!, {
    type: 'question', buttons: ['Connect', 'Cancel'], defaultId: 0, cancelId: 1,
    message: `Connect to ${host}:${port}?`,
    detail: 'Bromure will open an SSH connection to this address. Only allow servers you added yourself.',
  });
  if (r.response !== 0) return false;
  allowed.add(key);
  try { fs.writeFileSync(ALLOWED_FILE(), JSON.stringify([...allowed])); } catch {}
  return true;
}
ipcMain.handle('tcp:open', async (e, host: string, port: number) => {
  const wc = e.sender;
  const owner = docs.of(wc.id);   // the asking document, before the dialog
  if (!(await approveHost(e, host, port))) throw new Error('Connection not allowed.');
  if (wc.isDestroyed() || !docs.isCurrent(wc.id, owner)) throw new Error('Window closed.');
  return new Promise<number>((resolve, reject) => {
    const id = nextSock++;
    const s = net.connect({ host, port });
    s.setNoDelay(true);
    s.setKeepAlive(true, 30000);
    // Held paused (no 'data' listener) until the renderer has its stream and
    // says so (tcp:resume), as an accepted socket is: bytes that beat
    // tcpOpen's reply wait in the kernel and this socket's buffer — TCP's
    // own backpressure — instead of piling up in the renderer.
    // Its close / error wait too (heldEvents): the renderer never hears of
    // an id before it has a stream for it.
    const ev = heldEvents((kind, data, message) => { if (!wc.isDestroyed()) wc.send('tcp:event', id, kind, data, message); });
    s.once('connect', () => {
      // The window closed, or reloaded, while it connected: nobody to take it.
      if (wc.isDestroyed() || !docs.isCurrent(wc.id, owner)) { s.destroy(); reject(new Error('Window closed.')); return; }
      sockets.set(id, { s, owner });
      ownSockets(wc);
      accepted.hold(id, owner, () => { s.on('data', (d: Buffer) => ev.emit('data', new Uint8Array(d))); ev.resume(); });
      resolve(id);
    });
    s.once('error', err => { if (!sockets.has(id)) reject(new Error(friendlyNetError(err, host, port))); else ev.emit('error', null, err.message); });
    // A connect that failed was rejected above; its close is nobody's. One
    // that closes before tcp:resume keeps its `accepted` entry: the resume
    // still delivers the held close (CWE-362).
    s.on('close', () => { if (sockets.delete(id)) ev.emit('close'); });
    s.setTimeout(15000, () => { if (!sockets.has(id)) { s.destroy(); reject(new Error(`Timed out reaching ${host}:${port}`)); } else s.setTimeout(0); });
  });
});
const owned = (e: Electron.IpcMainEvent, id: number) => { const x = sockets.get(id); return x && x.owner === docs.of(e.sender.id) ? x.s : undefined; };
ipcMain.on('tcp:write', (e, id: number, data: Uint8Array) => {
  const s = owned(e, id);
  if (!s) return;
  // An accepted loopback connection writes through its flow control.
  const f = flowsAccepted.get(id);
  if (f) f.write(data); else s.write(data);
});
// Graceful: the renderer's last writes (sent just before) still reach the peer.
ipcMain.on('tcp:close', (e, id: number) => {
  accepted.drop(id, docs.of(e.sender.id));     // never resumed: nothing to deliver now
  const s = owned(e, id); if (s) { closeGracefully(s); sockets.delete(id); flowsAccepted.delete(id); }
});
/** A document's sockets, listeners and pending resumes go with it, at a
 *  reload or renderer restart (tcp:reset) or with its window: nothing is
 *  left to read them (CWE-401). */
function release(owner: number | undefined) {
  if (owner === undefined) return;
  accepted.dropOwner(owner);
  saves.release(owner);
  drags.release(owner);
  for (const [id, x] of sockets) if (x.owner === owner) { x.s.destroy(); sockets.delete(id); flowsAccepted.delete(id); }
  for (const [lid, l] of listeners) if (l.owner === owner) { l.srv.close(); listeners.delete(lid); }
}
// The preload's first message in each document, before any page script.
// Streaming saves (saveStreams.ts): opened after the user picks where.
const saves = new SaveStreams();
ipcMain.handle('save:open', async (e, name: string) => {
  const w = BrowserWindow.fromWebContents(e.sender)!;
  const owner = docs.of(e.sender.id);
  // The guest's name, as this system can store it: Windows' dialog would
  // refuse "a:b" or CON (dragFiles.localFileName).
  const r = await dialog.showSaveDialog(w, { defaultPath: localFileName(path.posix.basename(String(name).replace(/\\/g, '/')) || 'file') });
  if (r.canceled || !r.filePath || !docs.isCurrent(e.sender.id, owner)) return null;
  ownSockets(e.sender);
  return saves.open(owner, r.filePath);
});
ipcMain.handle('save:write', (e, id: number, data: Uint8Array) => saves.write(docs.of(e.sender.id), id, data));
ipcMain.handle('save:close', (e, id: number) => saves.close(docs.of(e.sender.id), id));
ipcMain.handle('save:abort', (e, id: number) => saves.abort(docs.of(e.sender.id), id));
// Dragging a file out (dragFiles.ts): the renderer downloads it into a
// private copy, then the drag starts from that copy.
const drags = new DragFiles(app.getPath('temp'));
ipcMain.handle('drag:open', (e, name: string) => { ownSockets(e.sender); return drags.open(docs.of(e.sender.id), name); });
ipcMain.handle('drag:write', (e, id: number, data: Uint8Array) => drags.write(docs.of(e.sender.id), id, data));
ipcMain.handle('drag:close', (e, id: number) => drags.close(docs.of(e.sender.id), id));
ipcMain.handle('drag:abort', (e, id: number) => drags.abort(docs.of(e.sender.id), id));
ipcMain.handle('drag:start', async (e, id: number) => {
  const owner = docs.of(e.sender.id);
  // The system's icon for the file's type; the app's when it has none.
  let icon = await app.getFileIcon(drags.ready(owner, id), { size: 'normal' }).catch(() => null);
  if (!icon || icon.isEmpty()) icon = nativeImage.createFromPath(path.join(__dirname, '..', 'build', 'icon.png')).resize({ width: 32, height: 32 });
  // Checked again after the wait: a reload meanwhile released the copy.
  if (e.sender.isDestroyed() || !docs.isCurrent(e.sender.id, owner)) return;
  e.sender.startDrag({ file: drags.started(owner, id), icon });
});
ipcMain.on('tcp:reset', e => { ownSockets(e.sender); release(docs.reset(e.sender.id)); });
/** Registered once per webContents. */
const owners = new WeakSet<Electron.WebContents>();
function ownSockets(wc: Electron.WebContents) {
  if (owners.has(wc)) return;
  owners.add(wc);
  const id = wc.id;
  wc.once('destroyed', () => release(docs.forget(id)));
}

// ── Loopback listener (a model sign-in's OAuth callback) ───────────────────
// The provider sends the browser back to http://localhost:<port>/… — the port
// the CLI in the host's throwaway sign-in VM listens on. Like the macOS
// client, we answer on 127.0.0.1:<port> HERE and the renderer splices each
// connection to the VM over SSH (`forward <vmIP> <port>`). Loopback only,
// unprivileged ports, a few per window, closed with the window.
const listeners = new Map<number, { srv: net.Server; owner: number }>();
let nextListen = 1;
ipcMain.handle('tcp:listen', async (e, port: number) => {
  if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new Error('Bad port.');
  const wc = e.sender;
  const owner = docs.of(wc.id);
  if ([...listeners.values()].filter(l => l.owner === owner).length >= 4) throw new Error('Too many listeners.');
  const lid = nextListen++;
  const srv = net.createServer(s => {
    // Node still hands over a connection it accepted before release()
    // closed this listener: its document is gone, so nobody can take it.
    if (wc.isDestroyed() || !docs.isCurrent(wc.id, owner)) { s.destroy(); return; }
    const id = nextSock++;
    // Held paused (no 'data' listener yet), and its close too, until the
    // renderer has its stream (heldEvents). Then flow-controlled both ways
    // (acceptedFlow.ts): any local process can connect, so neither direction
    // may buffer without bound.
    const ev = heldEvents((kind, data, message) => { if (!wc.isDestroyed()) wc.send('tcp:event', id, kind, data, message); });
    sockets.set(id, { s, owner });
    ownSockets(wc);
    const flow = acceptedFlow(s, fe => {
      if (fe.kind === 'data') ev.emit('data', fe.data);
      else if (!wc.isDestroyed()) wc.send('tcp:event', id, fe.kind);   // pause / resume: only once resumed
    });
    flowsAccepted.set(id, flow);
    accepted.hold(id, owner, () => {
      s.setNoDelay(true);
      flow.start();
      ev.resume();
    });
    s.on('error', () => {});
    // Closed before the renderer resumed it (the client gave up while the
    // forward was opening): the `accepted` entry stays, so the resume still
    // delivers this close and the renderer's stream ends (CWE-362).
    s.on('close', () => { sockets.delete(id); flowsAccepted.delete(id); ev.emit('close'); });
    wc.send('tcp:accept', lid, id);
  });
  await new Promise<void>((resolve, reject) => {
    srv.once('error', (err: any) => reject(new Error(err?.code === 'EADDRINUSE' ? `Port ${port} is in use on this computer.` : (err?.message ?? 'listen failed'))));
    srv.listen(port, '127.0.0.1', () => resolve());
  });
  srv.on('error', () => {});
  if (wc.isDestroyed() || !docs.isCurrent(wc.id, owner)) { srv.close(); throw new Error('Window closed.'); }
  listeners.set(lid, { srv, owner });
  ownSockets(wc);   // it goes with its document (release)
  return lid;
});
const accepted = resumeTable();
const flowsAccepted = new Map<number, AcceptedFlow>();
// The renderer's channel took these bytes of an accepted connection.
ipcMain.on('tcp:ack', (e, id: number, n: number) => { if (owned(e, id)) flowsAccepted.get(id)?.ack(+n); });
// Not `owned`: a socket that already closed is no longer in `sockets`, and
// its held close is exactly what this must deliver.
ipcMain.on('tcp:resume', (e, id: number) => { accepted.claim(id, docs.of(e.sender.id)); });
ipcMain.on('tcp:unlisten', (e, lid: number) => {
  const l = listeners.get(lid);
  if (l && l.owner === docs.of(e.sender.id)) { l.srv.close(); listeners.delete(lid); }
});

function friendlyNetError(err: any, host: string, port: number) {
  switch (err?.code) {
    case 'ECONNREFUSED': return `${host}:${port} refused the connection — is Remote Access on?`;
    case 'ENOTFOUND': return `Can't find ${host}.`;
    case 'EHOSTUNREACH': case 'ENETUNREACH': return `${host} isn't reachable from this network.`;
    case 'ETIMEDOUT': return `Timed out reaching ${host}:${port}`;
    default: return err?.message ?? 'Connection failed';
  }
}

// ── bromure.io HTTP (no CORS from the main process) ────────────────────────
const ALLOWED_API = /^https:\/\/([a-z0-9-]+\.)*bromure\.io\//;
ipcMain.handle('http', async (_e, url: string, init: { method: string; headers: Record<string, string>; body?: string }) => {
  if (!ALLOWED_API.test(url) && !process.env.BROMURE_API_DEV) throw new Error('blocked: ' + url);
  const r = await enet.fetch(url, { method: init.method, headers: init.headers, body: init.body });
  let json: any = {};
  try { json = await r.json(); } catch {}
  return { status: r.status, json };
});

ipcMain.on('open-mod', (_e, hash: unknown) => {
  if (typeof hash === 'string' && modRoute(hash)) createWindow(hash);
});
ipcMain.on('open-external', (_e, url: string) => { if (/^https?:\/\//.test(url)) shell.openExternal(url); });
ipcMain.on('win', (e, action: string) => {
  const w = BrowserWindow.fromWebContents(e.sender); if (!w) return;
  if (action === 'fullscreen') w.setFullScreen(!w.isFullScreen());
  else if (action === 'close') w.close(); else if (action === 'minimize') w.minimize();
  else if (action === 'maximize') w.isMaximized() ? w.unmaximize() : w.maximize();
});
ipcMain.on('set-title', (e, t: string) => BrowserWindow.fromWebContents(e.sender)?.setTitle(t));
ipcMain.handle('save-file', async (e, name: string, data: Uint8Array) => {
  const w = BrowserWindow.fromWebContents(e.sender)!;
  const r = await dialog.showSaveDialog(w, { defaultPath: localFileName(path.posix.basename(String(name).replace(/\\/g, '/')) || 'file') });
  if (r.canceled || !r.filePath) return false;
  fs.writeFileSync(r.filePath, Buffer.from(data));
  return true;
});
ipcMain.handle('deeplink:pending', () => { const d = pendingDeepLink; pendingDeepLink = null; return d; });

function handleDeepLink(url: string) {
  if (!url.startsWith(SCHEME + '://')) return;
  const hash = dashboardHash(url);
  if (hash && app.isReady()) { createWindow(hash); return; }
  if (mainWindow) { mainWindow.webContents.send('deeplink', url); if (mainWindow.isMinimized()) mainWindow.restore(); mainWindow.focus(); }
  else pendingDeepLink = url;
}
// Launching the app again (Start menu, or a deep link — which Windows and Linux
// pass as argv to a new process) brings the running window forward.
app.on('second-instance', (_e, argv) => {
  const u = argv.find(a => a.startsWith(SCHEME + '://'));
  if (u) handleDeepLink(u);
  else if (mainWindow) { if (mainWindow.isMinimized()) mainWindow.restore(); mainWindow.show(); mainWindow.focus(); }
});
app.on('open-url', (e, url) => { e.preventDefault(); handleDeepLink(url); });

// --- Updates (Windows): electron/updater.ts ---------------------------------
// Only a copy the installer put there (it has the uninstaller next to it): a
// zip build run from wherever it was unpacked isn't replaced by an install.
const UPDATABLE = process.platform === 'win32' && app.isPackaged && !SHOT && PRIMARY
  && fs.existsSync(path.join(path.dirname(process.execPath), 'uninstall.exe'));
let offeredUpdate = '';     // the version already offered in this run
let updating = false;
const box = (o: Electron.MessageBoxOptions) => mainWindow ? dialog.showMessageBox(mainWindow, o) : dialog.showMessageBox(o);
// `manual`: asked for from the menu, so every outcome is answered; the
// timer's checks only speak up for a version not offered yet.
async function checkForUpdates(manual: boolean) {
  if (updating) return;
  if (!UPDATABLE || !feedURL()) {
    if (manual) await box({ type: 'info', message: 'Updates aren’t available for this copy', detail: 'Only Bromure Client installed with its Windows installer updates itself.' });
    return;
  }
  // An x64 build on an arm64 PC moves to the native one.
  const arch = app.runningUnderARM64Translation ? 'arm64' : process.arch;
  let rel: Release | null;
  try { rel = await checkUpdate(app.getVersion(), arch, enet.fetch as Fetch); }
  catch (e: any) {
    log('update: check failed:', e?.message ?? e);
    if (manual) await box({ type: 'warning', message: 'Couldn’t check for updates', detail: String(e?.message ?? e) });
    return;
  }
  if (!rel) {
    if (manual) await box({ type: 'info', message: 'Bromure Client is up to date', detail: `Version ${app.getVersion()}.` });
    return;
  }
  if (!manual && offeredUpdate === rel.version) return;
  offeredUpdate = rel.version;
  const { response } = await box({
    type: 'info', buttons: ['Install and Restart', 'Later'], defaultId: 0, cancelId: 1,
    message: `Bromure Client ${rel.version} is available`,
    detail: `You have ${app.getVersion()}. Installing closes this window and its connections; the app starts again when it is done.`,
  });
  if (response !== 0 || updating) return;
  updating = true;
  const failed = (e: any) => {
    updating = false;
    log('update: install failed:', e?.message ?? e);
    box({ type: 'warning', message: 'The update couldn’t be installed', detail: String(e?.message ?? e) });
  };
  try {
    // Checked twice: the feed's SHA-256, then its Authenticode signer against
    // this app's own (a replaced CDN object can't forge that).
    const setup = await downloadUpdate(rel, enet.fetch as Fetch, process.execPath);
    // NSIS, silent: it stops the app, replaces it and starts it again.
    const child = spawn(setup, ['/S'], { detached: true, stdio: 'ignore' });
    child.once('error', failed);
    child.once('spawn', () => { child.unref(); app.quit(); });
  } catch (e) { failed(e); }
}
ipcMain.on('update:check', () => { checkForUpdates(true); });

app.whenReady().then(() => {
  if (!PRIMARY) return;
  // A crashed run's drag copies; only the primary instance owns the folder
  // (a second or screenshot instance would delete live ones).
  if (!SHOT) drags.sweep();
  stampStartMenuShortcut();
  // Serve the bundle from app:// (a real origin: IndexedDB/WebCrypto persist,
  // CSP applies) instead of file://.
  protocol.handle('app', req => {
    const u = new URL(req.url);
    let p = path.normalize(decodeURIComponent(u.pathname)).replace(/^([/\\])+/, '');
    const file = path.resolve(DIST, p || 'index.html');
    if (file !== DIST && !file.startsWith(DIST + path.sep)) return new Response('forbidden', { status: 403 });
    // pathToFileURL: a Windows path (drive letter, backslashes), or any path
    // with '#', '%' or '?' in it, is not a URL by concatenation.
    return enet.fetch(pathToFileURL(fs.existsSync(file) ? file : path.join(DIST, 'index.html')).href);
  });
  session.defaultSession.webRequest.onHeadersReceived((details, cb) => {
    cb({ responseHeaders: { ...details.responseHeaders,
      'Content-Security-Policy': ["default-src 'self'; script-src 'self'" + (process.env.BROMURE_DEV_URL ? " 'unsafe-inline'" : '') + "; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' blob:; font-src 'self' data:; connect-src 'self' https://bromure.io wss://bromure.io" + (DEV_ORIGINS ? ' ' + DEV_ORIGINS : '')] } });
  });
  const argLink = process.argv.find(a => a.startsWith(SCHEME + '://'));
  if (argLink) pendingDeepLink = argLink;
  const initialMod = dashboardHash(pendingDeepLink ?? '');
  if (initialMod) pendingDeepLink = null;
  mainWindow = createWindow(initialMod ?? process.env.BROMURE_HASH ?? '');
  mainWindow.on('closed', () => { mainWindow = null; stopBrowser(); });
  // What the update that started this run downloaded (electron/updater.ts);
  // not at once: its installer is still finishing, and holds its file.
  if (UPDATABLE) setTimeout(() => sweepDownloads(), SWEEP_AFTER_MS);
  if (UPDATABLE && feedURL()) {
    setTimeout(() => checkForUpdates(false), FIRST_CHECK_MS);
    setInterval(() => checkForUpdates(false), CHECK_EVERY_MS);
  }
});
// Linux network tunnel (electron/tunnel.ts): torn down with the app.
if (PRIMARY && !SHOT) setupTunnel(() => mainWindow);
if (PRIMARY) setupBrowser(() => mainWindow);
app.on('will-quit', () => { stopTunnel(); stopBrowser(); drags.clear(); });
app.on('window-all-closed', () => app.quit());
