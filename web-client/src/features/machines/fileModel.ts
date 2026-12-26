// FileExplorer.swift's FileExplorerModel: the Files pane's data, all read
// INSIDE the guest — one shell round trip per refresh lists the folder on
// show plus every unfolded folder, finds the repositories in play and their
// git status (base64-wrapped: names are raw bytes). Transfers ride the
// guest file service (`POST /vms/<id>/file`: read / write / mkdir / untar).
// While the VM is off or suspended, the host answers that service's `list`
// and `read` from its disk when asked so ("offline": true, OfflineFiles.swift):
// the pane reads it so, without git.

import type { RemoteHost } from '../../core/remote/host';
import { openSaveSink, type SaveSink, type DragOutBridge } from '../../platform';
import { runState, vmFor, workspaceFor } from './util';
import { RepoGitPrograms, shellQuote as q, b64ToBytes, bytesToB64, decodeUTF8, joinPath, safeRelativePath, dirname, lastPathComponent, fileBytes } from './util';
import { tarGzStream, type TarEntry } from './tar';
import { writeGuestFile, replaceGuestFile, type CopyIO } from '../../core/remote/chunkedWrite';
import { PieceSizer, checkSpace, opTimeout, wakeGroup } from '../../core/remote/upload';
import { encodePiece } from '../../core/remote/b64';
import { uploadQueue, type UploadContext, type UploadJob } from '../../core/remote/uploadQueue';
import { chunkedDownload, chunkFromReply, DownloadCancelled } from '../../core/remote/chunkedDownload';

/** One guest file operation (op, timeout s) → the guest's answer. */
type FileOp = (op: Record<string, unknown>, timeout?: number) => Promise<any>;

export type GitStatus = 'modified' | 'added' | 'untracked' | 'deleted' | 'renamed' | 'conflicted';
export const STATUS_TINT: Record<GitStatus, string> = {
  modified: 'var(--orange)', added: 'var(--green)', untracked: 'var(--green)', deleted: 'var(--red)', renamed: 'var(--blue)', conflicted: 'var(--purple)',
};
export const STATUS_BADGE: Record<GitStatus, string> = { modified: 'M', added: 'A', untracked: 'U', deleted: 'D', renamed: 'R', conflicted: '!' };

function porcelainStatus(xy: string): GitStatus | null {
  if (xy.length !== 2) return null;
  const x = xy[0], y = xy[1];
  if (x === '?' && y === '?') return 'untracked';
  if (x === 'U' || y === 'U' || (x === 'A' && y === 'A') || (x === 'D' && y === 'D')) return 'conflicted';
  if (x === 'R' || y === 'R') return 'renamed';
  if (x === 'D' || y === 'D') return 'deleted';
  if (x === 'A') return 'added';
  if ('MT'.includes(x) || 'MT'.includes(y)) return 'modified';
  return null;
}
export function parsePorcelain(raw: string): Map<string, GitStatus> {
  const out = new Map<string, GitStatus>();
  const tokens = raw.split('\0').filter(Boolean);
  for (let i = 0; i < tokens.length; i++) {
    const e = tokens[i];
    if (e.length <= 3) continue;
    const xy = e.slice(0, 2), path = e.slice(3);
    if ('RC'.includes(xy[0]) || 'RC'.includes(xy[1])) i++;
    const s = porcelainStatus(xy);
    if (s) out.set(path, s);
  }
  return out;
}

export interface FileNode {
  name: string; path: string; isDir: boolean; children: FileNode[]; status?: GitStatus; containsChanges: boolean;
  /** A copy into it, under way (or failed, until dismissed). */
  upload?: UploadJob;
}

/** A copy's staging file beside its destination (replaceGuestFile's
 *  `.bromure-<UUID>.part`): never shown, its row is the destination's. */
export const PART_NAME = /^\.bromure-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.part$/i;

export interface DiffLine { id: number; kind: 'hunk' | 'addition' | 'deletion' | 'context' | 'meta'; text: string; oldLine?: number; newLine?: number }
export function parseUnifiedDiff(diff: string): { lines: DiffLine[]; additions: number; deletions: number } {
  const lines: DiffLine[] = [];
  let o = 0, n = 0, id = 0, additions = 0, deletions = 0;
  for (const text of diff.split('\n')) {
    id++;
    if (text.startsWith('@@')) {
      const m = /^@@ -(\d+)(?:,\d+)? \+(\d+)/.exec(text);
      if (m) { o = +m[1]; n = +m[2]; }
      lines.push({ id, kind: 'hunk', text });
    } else if (text.startsWith('+') && !text.startsWith('+++')) { lines.push({ id, kind: 'addition', text: text.slice(1), newLine: n++ }); additions++; }
    else if (text.startsWith('-') && !text.startsWith('---')) { lines.push({ id, kind: 'deletion', text: text.slice(1), oldLine: o++ }); deletions++; }
    else if (text.startsWith(' ')) lines.push({ id, kind: 'context', text: text.slice(1), oldLine: o++, newLine: n++ });
    else if (text) lines.push({ id, kind: 'meta', text });
  }
  return { lines, additions, deletions };
}

export type Detail =
  | { kind: 'none' } | { kind: 'loading' }
  | { kind: 'diff'; doc: ReturnType<typeof parseUnifiedDiff> }
  | { kind: 'markdown'; text: string } | { kind: 'code'; text: string; language?: string }
  | { kind: 'image'; url: string } | { kind: 'video'; url: string | null; loading: boolean } | { kind: 'binary' } | { kind: 'tooLarge' } | { kind: 'error'; message: string };

const IMG = /\.(png|jpe?g|gif|webp|svg|bmp|ico|avif)$/i;
/** Videos the preview plays (the Mac's mp4 m4v mov), fetched only on "Play video". */
export const VIDEO = /\.(mp4|m4v|mov)$/i;
const MAX_PREVIEW = 512 * 1024, MAX_DIFF = 1024 * 1024, CHUNK = 6 * 1024 * 1024, MAX_IMAGE = 25 * 1024 * 1024, MAX_VIDEO = 500 * 1024 * 1024;

/** How long a listing may stay unanswered before it's asked for again. */
const SECOND_ASK_MS = 6000;

/** FileExplorerModel.listCommand: the folder's repository, each folder's
 *  entries, then the distinct repositories among them, one a line. */
export function listCommand(root: string, dirs: string[]): string {
  const listing = dirs.map(d => `printf '\\002%s\\001' ${q(d)}; find -L ${q(d)} -mindepth 1 -maxdepth 1 ! -name .git -printf '%y%f\\0' 2>/dev/null`).join('; ');
  return `{ t=$(git -C ${q(root)} rev-parse --show-toplevel 2>/dev/null); printf '%s\\003' "$t"; ${listing}; printf '\\003'; `
    + `for d in ${dirs.map(q).join(' ')}; do git -C "$d" rev-parse --show-toplevel 2>/dev/null; done | sort -u; true; } | base64 -w0`;
}

/** FileExplorerModel.statusCommand: each repository's porcelain status. */
export function statusCommand(repos: string[]): string {
  return `{ for r in ${repos.map(q).join(' ')}; do printf '\\002%s\\001' "$r"; `
    + `${RepoGitPrograms.off('"$r"')}git -C "$r" status --porcelain -z --ignore-submodules=dirty 2>/dev/null `
    + `|| printf '%s\\0' ${q(RepoGitPrograms.statusFailedLine)}; ${RepoGitPrograms.dirtySubmodules('"$r"', true)}done; true; } | base64 -w0`;
}

function parseListing(out: string) {
  const parts = splitBytes(b64ToBytes(out), 0x03, 3);
  const text = (b?: Uint8Array) => (b ? decodeUTF8(b).trim() : '');
  const byDir = new Map<string, { name: string; isDir: boolean }[]>();
  if (parts.length > 1) for (const sec of splitBytes(parts[1], 0x02).filter(s => s.length)) {
    const [k, v] = splitBytes(sec, 0x01, 2);
    const entries = v ? splitBytes(v, 0).filter(e => e.length) : [];
    byDir.set(decodeUTF8(k), entries.map(e => ({ name: decodeUTF8(e.subarray(1)), isDir: e[0] === 0x64 /* d */ })));
  }
  return { top: text(parts[0]) || null, byDir, repos: text(parts[2]).split('\n').filter(Boolean) };
}

function parseSections(out: string) {
  return splitBytes(b64ToBytes(out), 0x02).filter(s => s.length).map(sec => {
    const [k, v] = splitBytes(sec, 0x01, 2);
    return { top: decodeUTF8(k).trim(), porcelain: v ? decodeUTF8(v) : '' };
  });
}

/** The VM is off or suspended, and what shows was read from its disk: no
 *  git, so no changes are marked; a file dropped in starts it (`wake`). `unsettled`:
 *  it wasn't shut down cleanly, its last writes may be missing; `suspended`:
 *  what it wrote just before may still be in its memory. */
export type Offline = 'disk' | 'unsettled' | 'suspended';

export function offlineLine(o: Offline): string {
  return o === 'suspended' ? 'VM suspended: files read from its disk' : 'VM off: files read from its disk';
}
export function offlineText(o: Offline): string {
  return o === 'disk' ? 'Changed files aren\'t marked until the VM is on. Dropping a file here starts it.'
    : o === 'suspended' ? 'What the VM wrote just before may be missing. Changed files aren\'t marked until it\'s on. Dropping a file here starts it.'
    : 'The VM wasn\'t shut down cleanly: what it wrote last may be missing.';
}
export const offlineIcon = (o: Offline) => (o === 'disk' ? 'power' : o === 'suspended' ? 'pause.circle' : 'exclamationmark.triangle');

export class FileExplorerModel {
  profileID: string | null = null;
  root: string | null = null;
  repoRoot: string | null = null;
  expanded = new Set<string>();
  rootNodes: FileNode[] = [];
  statuses = new Map<string, GitStatus>();
  origins = new Map<string, { repo: string; path: string }>();
  statusFailed = false;
  loading = false;
  loadError: string | null = null;
  changedOnly = false;
  transferText: string | null = null;
  selectedPath: string | null = null;
  detail: Detail = { kind: 'none' };
  detailMode: 'diff' | 'preview' = 'preview';
  offline: Offline | null = null;
  version = 0;

  private manualRoot: string | null = null;
  private contextCwd: string | null = null;
  private contextRepo: string | null = null;
  private refreshGen = 0;
  private detailGen = 0;
  private shownDetailKey: string | null = null;
  refreshInFlight = false;
  private listeners = new Set<() => void>();
  private imageURL: string | null = null;
  /** A folder drop's note (members it left out), until dismissed. */
  uploadNote: string | null = null;
  /** Copies that just ended, shown until a listing has them. */
  private landed = new Map<string, boolean>();
  private uploadsSeen = new Map<UploadJob, string>();
  private unsubscribeUploads: () => void;

  constructor(private host: RemoteHost) {
    this.unsubscribeUploads = uploadQueue.subscribe(() => this.uploadsChanged());
  }

  /** This pane's copies: into the machine on show, from any pane. */
  uploads(): UploadJob[] {
    const ws = this.profileID;
    return ws ? uploadQueue.of(t => t.kind === 'files' && t.host === this.host.target.id && t.workspaceID === ws) : [];
  }
  /** Copies still to make or under way, for the header. */
  get uploadCount() { return this.uploads().filter(j => j.active).length; }

  private uploadsChanged() {
    const now = new Map(this.uploads().map(j => [j, j.target.dest]));
    let landed = false;
    for (const [job, dest] of this.uploadsSeen) {
      if (now.has(job) || job.phase !== 'done') continue;
      this.landed.set(dest, !!job.target.isDir);
      landed = true;
    }
    this.uploadsSeen = now;
    this.rebuild();
    this.emit();
    if (landed) void this.refresh();
  }
  dismissUploadNote() { this.uploadNote = null; this.emit(); }

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  snapshot = () => this.version;
  private emit() { this.version++; for (const l of [...this.listeners]) l(); }

  get canGoUp() { return (this.root ?? '/') !== '/'; }
  get canTransfer() { return !!this.root && !!this.profileID; }
  /** Files can be dropped in, also while it's off or suspended: the copy
   *  starts it (`wake`, upload.ts waking). */
  get canReceive() { return this.canTransfer; }
  /** The folders read from its disk, which doesn't change while it's off. */
  private offlineDirs: string[] = [];

  /** RemoteHostController.checkGuestReachable: off or suspended, by the
   *  host's /state (one the state doesn't list is asked of the guest). */
  private down(): 'off' | 'suspended' | null { return this.profileID ? this.downFor(this.profileID) : null; }
  private downFor(profileID: string): 'off' | 'suspended' | null {
    const ws = workspaceFor(this.host.state, profileID), vm = vmFor(this.host.state, profileID);
    if (ws == null && vm == null) return null;
    const s = runState(ws, vm);
    return s === 'off' || s === 'suspended' ? s : null;
  }
  get selectionHasDiff() { const s = this.selectedPath ? this.statuses.get(this.selectedPath) : undefined; return !!s && s !== 'untracked' && s !== 'added'; }

  private exec(cmd: string, timeout = 30, priority = 1) {
    if (!this.profileID) return Promise.reject(new Error('The machine isn\'t running.'));
    return this.host.guestExec(this.profileID, cmd, timeout, priority);
  }
  /** Run a command that only reads, asked again once when the first request
   *  fails or stays unanswered: one lost on a link that has silently died
   *  would be waited on for its whole timeout. The first answer counts. */
  private execRead(cmd: string, timeout: number): Promise<string> {
    return new Promise((resolve, reject) => {
      let asked = 0, failed = 0;
      const ask = () => {
        asked++;
        this.exec(cmd, timeout, 2).then(resolve, e => {
          if (++failed === 2) reject(e); else again();
        }).finally(() => clearTimeout(timer));
      };
      const again = () => { if (asked === 1) ask(); };
      const timer = setTimeout(again, SECOND_ASK_MS);
      ask();
    });
  }
  private fileOp(op: Record<string, unknown>, timeout = 30) {
    if (!this.profileID) return Promise.reject(new Error('The machine isn\'t running.'));
    return this.host.guestFileOp(this.profileID, op, timeout);
  }
  /** File ops pinned to the workspace a transfer started on. The pane keeps
   *  this model across selections (setLocation), so `fileOp` follows the
   *  current one: a copy's writes, reads and cleanup must not — a failed
   *  upload's `remove` would otherwise hit the same path in the workspace
   *  selected since, and closing the pane would strand the partial file. */
  private transferOps(profileID: string): FileOp {
    // From the disk of a VM that isn't on, as the listing was: fixed when the
    // copy starts (the pane may move or close while it goes on), or once the
    // pane finds that VM down while it does.
    const fromDisk = this.offline != null && this.profileID === profileID;
    return (op, timeout = 30) => this.host.guestFileOp(profileID,
      fromDisk || (this.offline != null && this.profileID === profileID) ? { ...op, offline: true } : op, timeout);
  }

  setLocation(profileID: string | null, cwd: string | null, repoHint: string | null) {
    const changed = profileID !== this.profileID || cwd !== this.contextCwd || repoHint !== this.contextRepo;
    if (changed) this.manualRoot = null;
    this.contextCwd = cwd; this.contextRepo = repoHint;
    const newRoot = this.manualRoot ?? repoHint ?? cwd;
    if (!changed && newRoot === this.root) return;
    this.profileID = profileID;
    this.show(newRoot);
  }
  goUp() {
    if (!this.root || this.root === '/') return;
    this.manualRoot = dirname(this.root) || '/';
    this.show(this.manualRoot);
  }
  enter(dir: string) { if (!this.root) return; this.manualRoot = joinPath(this.root, dir); this.show(this.manualRoot); }
  toggleExpanded(dir: string) {
    if (this.expanded.has(dir)) { this.expanded.delete(dir); this.rebuild(); this.emit(); }
    else { this.expanded.add(dir); this.emit(); void this.refresh(); }
  }
  expand(dirs: Iterable<string>) {
    let added = false;
    for (const d of dirs) if (!this.expanded.has(d)) { this.expanded.add(d); added = true; }
    if (added) void this.refresh();
  }
  setChangedOnly(v: boolean) { this.changedOnly = v; this.emit(); }

  private show(root: string | null) {
    this.root = root;
    this.repoRoot = root && this.contextRepo && (root === this.contextRepo || root.startsWith(this.contextRepo + '/')) ? this.contextRepo : null;
    this.refreshGen++; this.detailGen++;
    this.shownDetailKey = null;
    this.rootNodes = []; this.statuses = new Map(); this.origins = new Map(); this.expanded = new Set();
    this.selectedPath = null; this.setDetail({ kind: 'none' });
    this.loadError = null; this.loading = root != null; this.refreshInFlight = false;
    this.lastListings = new Map(); this.statusFailed = false; this.statusMisses = 0;
    this.offline = null; this.offlineDirs = [];
    this.emit();
    if (root) void this.refresh();
  }

  async pollRefresh() { if (!this.refreshInFlight) await this.refresh(true); }

  private statusMisses = 0;
  private lastListings = new Map<string, { name: string; isDir: boolean }[]>();

  /** Two round trips: the files show as soon as they're listed, whatever git
   *  takes (or never answers) in a big repository. */
  async refresh(polled = false) {
    const root = this.root;
    if (!root) return;
    const gen = ++this.refreshGen;
    this.refreshInFlight = true;
    const stale = () => gen !== this.refreshGen || root !== this.root;
    try {
      const dirs = [root, ...[...this.expanded].sort().map(d => joinPath(root, d))];
      const down = this.down();
      if (down) {
        // Its disk doesn't change while it's down: a poll asks nothing.
        if (polled && this.offline != null && (this.offline === 'suspended') === (down === 'suspended') && sameList(this.offlineDirs, dirs)) return;
        await this.readFromDisk(root, dirs, down === 'suspended', stale);
        return;
      }
      let repos: string[];
      try {
        const listed = parseListing(await this.execRead(listCommand(root, dirs), 15));
        if (stale()) return;
        this.repoRoot = listed.top;
        this.lastListings = listed.byDir;
        this.landed.clear();
        repos = listed.repos;
      } catch (e: any) {
        if (stale()) return;
        // It went down while the guest was asked: its disk, in this refresh.
        const now = this.down();
        if (now) { await this.readFromDisk(root, dirs, now === 'suspended', stale); return; }
        this.loadError = e?.message ?? String(e);
        this.loading = false;
        this.emit();
        return;
      }
      // The marks of the last status stay until the new one is in.
      const wasOff = this.offline != null;
      this.offline = null; this.offlineDirs = [];
      this.rebuild();
      this.loadError = null; this.loading = false;
      this.emit();
      // On again: the selected file as the guest has it.
      if (wasOff && this.selectedPath) void this.loadDetail();

      let sections: { top: string; porcelain: string }[] = [];
      try {
        if (repos.length) sections = parseSections(await this.exec(statusCommand(repos)));
        if (stale()) return;
        this.statusMisses = 0;
      } catch {
        if (stale()) return;
        // One lost answer keeps the marks; without any, or twice in a row,
        // say they aren't known.
        if (++this.statusMisses < 2 && this.statuses.size) return;
        this.statuses = new Map(); this.origins = new Map(); this.statusFailed = true;
        this.rebuild(); this.emit();
        return;
      }
      const { statuses, origins } = mapStatuses(root, sections);
      this.statuses = statuses; this.origins = origins;
      this.statusFailed = sections.some(s => s.porcelain.split('\0').includes(RepoGitPrograms.statusFailedLine));
      this.rebuild();
      this.emit();
      if (this.selectedPath) await this.loadDetail();
    } finally {
      if (gen === this.refreshGen) this.refreshInFlight = false;
    }
  }

  /** The same folders while the VM is off, from its disk: the file
   *  service's `list`. An older host refuses it: that shows as today. */
  private async readFromDisk(root: string, dirs: string[], suspended: boolean, stale: () => boolean) {
    const byDir = new Map<string, { name: string; isDir: boolean }[]>();
    let unsettled = false, failure: string | null = null;
    for (const dir of dirs) {
      try {
        const r = await this.fileOp({ op: 'list', path: dir, offline: true });
        if (stale()) return;
        unsettled ||= r?.unsettled === true;
        const entries: unknown[] = Array.isArray(r?.entries) ? r.entries : [];
        byDir.set(dir, entries.flatMap(e => {
          const o = e as { name?: unknown; dir?: unknown };
          return typeof o?.name === 'string' && o.name !== '.git' ? [{ name: o.name, isDir: o.dir === true }] : [];
        }));
      } catch (e: any) {
        if (stale()) return;
        // An unfolded folder that's gone only shows empty.
        if (dir === root) { failure = e?.message ?? String(e); break; }
      }
    }
    const was = this.offline;
    this.offline = failure == null ? (suspended ? 'suspended' : unsettled ? 'unsettled' : 'disk') : null;
    this.offlineDirs = failure == null ? dirs : [];
    this.lastListings = byDir;
    this.statuses = new Map(); this.origins = new Map(); this.statusFailed = false; this.statusMisses = 0;
    this.rebuild();
    this.loadError = failure; this.loading = false;
    this.emit();
    if (was == null && this.offline != null && this.selectedPath) {
      this.detailMode = 'preview';
      await this.loadDetail();
    }
  }

  private rebuild() {
    if (!this.root) return;
    const dirty = new Set<string>();
    for (const k of this.statuses.keys()) { let p = k; let i; while ((i = p.lastIndexOf('/')) > 0) { p = p.slice(0, i); dirty.add(p); } }
    // Copies into a folder on show have their row at once: the file's own
    // when it's already there, else one of their own.
    const into = new Map<string, { name: string; isDir: boolean; job?: UploadJob }[]>();
    const put = (dest: string, isDir: boolean, job?: UploadJob) => {
      const dir = dirname(dest), list = into.get(dir) ?? [];
      list.push({ name: lastPathComponent(dest), isDir, job });
      into.set(dir, list);
    };
    for (const [dest, isDir] of this.landed) put(dest, isDir);
    for (const job of this.uploads()) put(job.target.dest, !!job.target.isDir, job);
    const build = (abs: string, rel: string): FileNode[] => {
      const listed = (this.lastListings.get(abs) ?? []).filter(e => !PART_NAME.test(e.name));
      const extra = into.get(abs) ?? [];
      const names = new Set(listed.map(e => e.name));
      const entries = [...listed];
      for (const u of extra) if (!names.has(u.name)) { names.add(u.name); entries.push({ name: u.name, isDir: u.isDir }); }
      const out = entries.map(e => {
        const path = rel ? `${rel}/${e.name}` : e.name;
        const n: FileNode = { name: e.name, path, isDir: e.isDir, children: [], containsChanges: false };
        // The newest copy to that name is the row's.
        const job = extra.filter(u => u.name === e.name && u.job).pop()?.job;
        if (job) n.upload = job;
        if (e.isDir) { n.containsChanges = dirty.has(path); if (this.expanded.has(path)) n.children = build(joinPath(abs, e.name), path); }
        else n.status = this.statuses.get(path);
        return n;
      });
      return out.sort((a, b) => (a.isDir !== b.isDir ? (a.isDir ? -1 : 1) : a.name.localeCompare(b.name, undefined, { sensitivity: 'base' })));
    };
    this.rootNodes = build(this.root, '');
  }

  // ── selection + detail ─────────────────────────────────────────────────

  select(path: string | null) {
    this.selectedPath = path;
    const s = path ? this.statuses.get(path) : undefined;
    this.detailMode = s && s !== 'untracked' && s !== 'added' ? 'diff' : 'preview';
    this.emit();
    void this.loadDetail();
  }
  setDetailMode(m: 'diff' | 'preview') { if (m !== this.detailMode) { this.detailMode = m; this.emit(); void this.loadDetail(); } }
  private setDetail(d: Detail) {
    if (this.imageURL && !((d.kind === 'image' || d.kind === 'video') && d.url === this.imageURL)) { URL.revokeObjectURL(this.imageURL); this.imageURL = null; }
    this.detail = d;
  }

  private async loadDetail() {
    const root = this.root, path = this.selectedPath;
    if (!root || !path) { this.setDetail({ kind: 'none' }); this.shownDetailKey = null; this.emit(); return; }
    const gen = ++this.detailGen;
    const key = `${path}|${this.detailMode}`;
    if (this.shownDetailKey !== key) { this.setDetail({ kind: 'loading' }); this.shownDetailKey = key; this.emit(); }
    try {
      if (this.detailMode === 'diff' && this.selectionHasDiff) {
        const o = this.origins.get(path);
        const [qr, qf] = o ? [q(o.repo), q(o.path)] : [q(root), q(path)];
        const out = await this.exec(`${RepoGitPrograms.off(qr)}git -C ${qr} diff HEAD --no-color ${RepoGitPrograms.diffFlags} -- ${qf} | head -c ${MAX_DIFF} | base64 -w0`);
        if (gen !== this.detailGen) return;
        this.setDetail({ kind: 'diff', doc: parseUnifiedDiff(decodeUTF8(b64ToBytes(out))) });
      } else if (this.statuses.get(path) === 'deleted') {
        if (gen !== this.detailGen) return;
        this.setDetail({ kind: 'error', message: 'File was deleted — switch to Diff to see what was removed.' });
      } else if (VIDEO.test(path)) {
        // Shown as a "Play video" button; nothing is read until it's pressed.
        if (this.detail.kind === 'video' && this.shownDetailKey === key) return;
        this.setDetail({ kind: 'video', url: null, loading: false });
      } else if (IMG.test(path)) {
        if (this.detail.kind === 'image' && this.shownDetailKey === key) return;   // a poll: keep the shown picture
        if (!this.profileID) throw new Error('The machine isn\'t running.');
        const bytes = await this.readAll(this.transferOps(this.profileID), joinPath(root, path), MAX_IMAGE);
        if (gen !== this.detailGen) return;
        if (!bytes) { this.setDetail({ kind: 'tooLarge' }); }
        else {
          const ext = path.split('.').pop()!.toLowerCase();
          const mime = ext === 'svg' ? 'image/svg+xml' : ext === 'jpg' ? 'image/jpeg' : `image/${ext}`;
          const url = URL.createObjectURL(new Blob([bytes as BlobPart], { type: mime }));
          this.setDetail({ kind: 'image', url }); this.imageURL = url;
        }
      } else {
        let data: Uint8Array;
        if (this.offline != null) {
          const r = await this.fileOp({ op: 'read', path: joinPath(root, path), offline: true, offset: 0, length: MAX_PREVIEW + 1 });
          data = typeof r?.data === 'string' ? b64ToBytes(r.data) : new Uint8Array();
        } else {
          data = b64ToBytes(await this.exec(`head -c ${MAX_PREVIEW + 1} ${q(root)}/${q(path)} | base64 -w0`));
        }
        if (gen !== this.detailGen) return;
        if (data.length > MAX_PREVIEW) this.setDetail({ kind: 'tooLarge' });
        else if (data.subarray(0, 8192).includes(0)) this.setDetail({ kind: 'binary' });
        else {
          const text = decodeUTF8(data);
          const ext = (path.split('.').pop() ?? '').toLowerCase();
          this.setDetail(ext === 'md' || ext === 'markdown' ? { kind: 'markdown', text } : { kind: 'code', text, language: ext });
        }
      }
    } catch (e: any) {
      if (gen !== this.detailGen) return;
      this.setDetail({ kind: 'error', message: e?.message ?? String(e) });
    }
    this.emit();
  }

  /** "Play video": fetch the selected video (≤ 500 MB) and show it. */
  async playVideo() {
    const root = this.root, path = this.selectedPath, d = this.detail;
    if (!root || !path || d.kind !== 'video' || d.url || d.loading) return;
    const gen = this.detailGen;
    this.setDetail({ kind: 'video', url: null, loading: true }); this.emit();
    try {
      if (!this.profileID) throw new Error('The machine isn\'t running.');
      const bytes = await this.readAll(this.transferOps(this.profileID), joinPath(root, path), MAX_VIDEO);
      if (gen !== this.detailGen) return;
      if (!bytes) this.setDetail({ kind: 'tooLarge' });
      else {
        const ext = path.split('.').pop()!.toLowerCase();
        const url = URL.createObjectURL(new Blob([bytes as BlobPart], { type: ext === 'mov' ? 'video/quicktime' : 'video/mp4' }));
        this.setDetail({ kind: 'video', url, loading: false }); this.imageURL = url;
      }
    } catch (e: any) {
      if (gen !== this.detailGen) return;
      this.setDetail({ kind: 'error', message: e?.message ?? String(e) });
    }
    this.emit();
  }

  // ── transfers ──────────────────────────────────────────────────────────

  /** Read a guest file in CHUNKs, `parallel` reads in flight, each chunk
   *  handed to `onChunk` in file order (chunkedDownload.ts). Stops at EOF, or
   *  with false once the file is known to be more than `cap` bytes. */
  private async readChunks(ops: FileOp, guestPath: string, onChunk: (data: Uint8Array) => void | Promise<void>,
                           cap = Infinity, progress?: (n: number) => void, cancelled?: () => boolean): Promise<boolean> {
    let over = false;
    try {
      await chunkedDownload({
        chunk: CHUNK,
        read: async (offset, length) => chunkFromReply(await ops({ op: 'read', path: guestPath, offset, length }, 60), b64ToBytes),
        write: onChunk,
        progress: (n, total) => {
          if (n > cap || (total ?? 0) > cap) { over = true; throw new DownloadCancelled(); }
          progress?.(n);
        },
        cancelled,
      });
    } catch (e) {
      if (over) return false;
      throw e;
    }
    return true;
  }

  /** The whole file, for a bounded preview; null past `cap` bytes. */
  private async readAll(ops: FileOp, guestPath: string, cap: number): Promise<Uint8Array | null> {
    const chunks: Uint8Array[] = [];
    let size = 0;
    if (!await this.readChunks(ops, guestPath, d => { chunks.push(d); size += d.length; }, cap)) return null;
    const out = new Uint8Array(size);
    let at = 0;
    for (const c of chunks) { out.set(c, at); at += c.length; }
    return out;
  }

  /** Save to Downloads: ask where, then write each chunk there as it
   *  arrives — never the whole file in memory (CWE-400). */
  async saveToDownloads(relPath: string, open: (name: string) => Promise<SaveSink | null> = openSaveSink) {
    if (!this.root || !this.profileID) return;
    const name = lastPathComponent(relPath);
    // Fixed before the dialog: the pane may move (another session, folder,
    // or closed) while the user picks where — the save is still of the file
    // they chose, on the machine they chose it on.
    const ops = this.transferOps(this.profileID);
    const source = joinPath(this.root, relPath);
    let sink: SaveSink | null = null;
    try {
      sink = await open(name);
      if (!sink) return;
      const out = sink;
      await this.readChunks(ops, source, d => out.write(d), Infinity, n => {
        this.transferText = `Copying ${name} out… ${fileBytes(n)}`; this.emit();
      });
      sink = null;
      await out.close();
      this.transferText = null; this.emit();
    } catch (e: any) {
      if (sink) await sink.abort().catch(() => {});
      this.loadError = e?.message ?? String(e); this.transferText = null; this.emit();
    }
  }

  /** Drag a file out (desktop app): download it into a local copy, then
   *  start the system drag from that copy (electron/dragFiles.ts). The drag
   *  can only start while the button is still held: let go first, and the
   *  download stops. */
  async dragOut(relPath: string, bridge: DragOutBridge, released: () => boolean) {
    if (!this.root || !this.profileID) return;
    const name = lastPathComponent(relPath);
    const ops = this.transferOps(this.profileID);
    const source = joinPath(this.root, relPath);
    let id: number | null = null;
    try {
      const drag = id = await bridge.open(name);
      await this.readChunks(ops, source, d => bridge.write(drag, d), Infinity, n => {
        this.transferText = `Copying ${name} out… ${fileBytes(n)}`; this.emit();
      }, released);
      await bridge.close(drag);
      if (released()) throw new DownloadCancelled();
      this.transferText = null; this.emit();
      await bridge.start(drag);
    } catch (e: any) {
      if (id != null) await bridge.abort(id).catch(() => {});
      this.loadError = e instanceof DownloadCancelled
        ? `“${name}” was let go before it was copied: hold it until the drag starts, or use Save to Downloads.`
        : e?.message ?? String(e);
      this.transferText = null; this.emit();
    }
  }

  /** Copies' file ops: on the uploads' own connection (`bulk`), pinned to
   *  the workspace they were dropped on (see transferOps). */
  private bulkOps(profileID: string): FileOp {
    return (op, timeout = 30) => this.host.guestFileOp(profileID, op, timeout, 'bulk');
  }

  /** Copy dropped files (and whole folders, as one archive) into the folder
   *  on show: each a job in the app's upload queue (two at a time), with its
   *  row at once. */
  receive(items: { name: string; isDir: boolean; file?: File; entries?: TarEntry[] }[], intoDir?: string): UploadJob[] {
    if (!this.root || !this.canReceive || !this.profileID) return [];
    const base = intoDir ? joinPath(this.root, intoDir) : this.root;
    const ws = this.profileID;
    // One wake for the whole drop: once the workspace has answered, none of
    // its files starts it again (one the user stops meanwhile stays off).
    const wake = wakeGroup(this.bulkOps(ws));
    const jobs: UploadJob[] = [];
    for (const it of items) {
      const name = safeRelativePath(it.name);
      if (!name || name.includes('/')) continue;      // a drop's top-level item is one name
      if (!it.isDir && !it.file) continue;
      const dest = joinPath(base, name);
      const entries = it.entries ?? [];
      const total = it.isDir ? entries.reduce((n, e) => n + (e.file?.size ?? 0), 0) : it.file!.size;
      jobs.push(uploadQueue.add({
        name, total,
        target: { host: this.host.target.id, workspaceID: ws, dest, kind: 'files', isDir: it.isDir },
        run: async ctx => {
          // "Starting the workspace…" only when it's off as its turn comes.
          const ops = wake(this.downFor(ws) ? ctx.starting : undefined);
          if (!it.isDir) { await uploadFile(ops, it.file!, dest, ctx); return; }
          const note = await uploadFolder(ops, name, entries, dest, total, ctx);
          if (note) { this.uploadNote = note; this.emit(); }
        },
      }));
    }
    return jobs;
  }

  dispose() { this.refreshGen++; this.detailGen++; this.setDetail({ kind: 'none' }); this.listeners.clear(); this.unsubscribeUploads(); }
}

/** How a copy's pieces go: sized to the link, stopped by Stop Copying, and
 *  "connection lost" while waiting it out (upload.ts). */
const copyIO = (ctx: UploadContext): CopyIO => ({ signal: ctx.signal, waiting: ctx.waiting, chunk: new PieceSizer() });

/** A dropped file lands on its destination only once complete: a copy
 *  that fails part-way leaves a file already there untouched. */
export async function uploadFile(ops: FileOp, file: File, guestPath: string, ctx: UploadContext, done = 0) {
  const io = copyIO(ctx);
  await checkSpace(ops, dirname(guestPath) || '/', file.size, lastPathComponent(guestPath), io);
  await replaceGuestFile(() => file, guestPath, undefined, ops, encodePiece, sent => ctx.progress(done + sent), io);
}

/** A dropped folder: one .tgz into the guest's /tmp, unpacked there into
 *  `guestDir`; file by file when the guest can't unpack it. Progress counts
 *  the folder's own bytes as the archive reads them. */
export async function uploadFolder(ops: FileOp, name: string, entries: TarEntry[], guestDir: string,
                                   total: number, ctx: UploadContext): Promise<string | null> {
  const io = copyIO(ctx);
  await checkSpace(ops, dirname(guestDir) || '/', total, name, io);
  // The archive waits in /tmp first (compressed, at most about its files).
  await checkSpace(ops, '/tmp', total, name, io);
  const guestArchive = `/tmp/bromure-drop-${crypto.randomUUID().toUpperCase()}.tgz`;
  let read = 0;
  // Owner-only while it fills and until it's unpacked (CWE-200).
  await writeGuestFile(tarGzStream(entries, n => { read += n; ctx.progress(Math.min(read, total)); }),
                       guestArchive, undefined, ops, encodePiece, undefined, true, io);
  ctx.finishing();
  try {
    const r = await ops({ op: 'untar', path: guestDir, archive: guestArchive }, opTimeout('untar'));
    const skipped = r?.skippedCount ?? 0;
    return skipped > 0 ? `${skipped} items in “${name}” weren't copied: they point outside the folder or aren't regular files.` : null;
  } catch {
    await ops({ op: 'remove', path: guestArchive }, opTimeout('remove')).catch(() => {});
    if (ctx.signal.aborted) return null;
    await ops({ op: 'mkdir', path: guestDir });
    let done = 0;
    for (const e of entries) {
      const rel = safeRelativePath(e.path);
      if (!rel) continue;                            // would escape the folder: never written
      const dest = joinPath(guestDir, rel);
      if (e.dir) await ops({ op: 'mkdir', path: dest });
      else if (e.file) { await uploadFile(ops, e.file, dest, ctx, done); done += e.file.size; }
    }
    return null;
  }
}

const sameList = (a: string[], b: string[]) => a.length === b.length && a.every((x, i) => x === b[i]);

function splitBytes(b: Uint8Array, sep: number, max = Infinity): Uint8Array[] {
  const out: Uint8Array[] = [];
  let start = 0;
  for (let i = 0; i < b.length && out.length < max - 1; i++) if (b[i] === sep) { out.push(b.subarray(start, i)); start = i + 1; }
  out.push(b.subarray(start));
  return out;
}

function mapStatuses(root: string, sections: { top: string; porcelain: string }[]) {
  const statuses = new Map<string, GitStatus>(), origins = new Map<string, { repo: string; path: string }>();
  const rootPrefix = root.endsWith('/') ? root : root + '/';
  for (const { top, porcelain } of sections) {
    if (!top) continue;
    const parsed = parsePorcelain(porcelain);
    if (top === root) for (const [k, v] of parsed) { statuses.set(k, v); origins.set(k, { repo: top, path: k }); }
    else if (root.startsWith(top + '/')) {
      const prefix = root.slice(top.length + 1) + '/';
      for (const [k, v] of parsed) if (k.startsWith(prefix)) { const rel = k.slice(prefix.length); statuses.set(rel, v); origins.set(rel, { repo: top, path: k }); }
    } else if (top.startsWith(rootPrefix)) {
      const prefix = top.slice(rootPrefix.length) + '/';
      for (const [k, v] of parsed) { statuses.set(prefix + k, v); origins.set(prefix + k, { repo: top, path: k }); }
    }
  }
  return { statuses, origins };
}
