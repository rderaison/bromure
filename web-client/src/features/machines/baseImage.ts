// Base-image updates for a server that has them (GET /base-image: the Linux
// daemon; an older one answers 404 and nothing shows). The Mac's two pieces:
// the chooser after a base install (BaseImageUpdateChooser.swift) and the
// per-workspace state of Base Image details (BaseImageWorkspaceRow), here as
// a notice, a chooser sheet and a line in the editor's Resources pane.
//
//   GET  /base-image → {current, workspaces: [{id, name, base, state, onOlderBase}]}
//   POST /base-image/workspaces/<id> {update} → {current, workspace: <row>}
//
// No React in here, so the rules can be tested.

import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';

export type BaseState = 'notStarted' | 'current' | 'updatesAtNextStart' | 'kept' | 'older' | 'unknown';
const STATES: readonly BaseState[] = ['notStarted', 'current', 'updatesAtNextStart', 'kept', 'older', 'unknown'];

export interface BaseRow { id: string; name: string; base: string | null; state: BaseState; onOlderBase: boolean }
export interface BaseDoc { current: string | null; workspaces: BaseRow[] }

const str = (x: unknown) => (typeof x === 'string' && x ? x : null);

export function parseRow(x: any): BaseRow | null {
  if (!x || typeof x.id !== 'string' || !x.id) return null;
  const state = STATES.includes(x.state) ? (x.state as BaseState) : 'unknown';
  return { id: x.id.toLowerCase(), name: typeof x.name === 'string' ? x.name : '', base: str(x.base), state, onOlderBase: x.onOlderBase === true };
}

/** The document, or null when it isn't one (the route's missing, say). */
export function parseBaseDoc(j: any): BaseDoc | null {
  if (!j || typeof j !== 'object' || !Array.isArray(j.workspaces)) return null;
  return { current: str(j.current), workspaces: j.workspaces.map(parseRow).filter((r: BaseRow | null): r is BaseRow => !!r) };
}

/** The workspaces with something to decide: on an older (or unknown) base,
 *  nothing chosen yet for the current one. */
export function undecided(d: BaseDoc | null): BaseRow[] {
  if (!d?.current) return [];
  return d.workspaces.filter(w => w.onOlderBase && (w.state === 'older' || w.state === 'unknown'))
    .sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' }));
}

/** What a "Later" puts off: this base, these workspaces. A new base, or
 *  another workspace to decide, brings the notice back. */
export const noticeKey = (d: BaseDoc | null) => {
  const rows = undecided(d);
  return rows.length ? `${d!.current}|${rows.map(r => r.id).sort().join(',')}` : '';
};

export function noticeTitle(current: string) { return `A newer base image (v${current}) is available`; }
export function noticeDetail(n: number) {
  return n === 1 ? '1 workspace is on an older base: choose whether it updates.' : `${n} workspaces are on an older base: choose which ones update.`;
}

/** The chooser row's line (BaseImageUpdateChooser WorkspaceRow.detail). On
 *  this server an Update never restarts a running workspace: it changes at
 *  its next start. */
export function chooserDetail(update: boolean, running: boolean, baseUnknown = false): string {
  const lead = [running && 'Running', baseUnknown && 'Base unknown'].filter(Boolean).join(' · ');
  const what = update ? 'updates at its next start' : 'keeps its current disk';
  return lead ? `${lead} · ${what}` : what[0].toUpperCase() + what.slice(1);
}

export const CHOOSER_NOTE = "Updating resets the workspace's system disk: software installed inside it is removed; home and project folders stay. Kept workspaces won't ask again for this base.";

export function chooserCount(updating: number, of: number) { return `${updating} of ${of} to update`; }

/** The Resources pane's system-disk line (ProfileViews diskMetadata, with
 *  Base Image details' state). Null: say what it said before. */
export function diskStatus(row: BaseRow | undefined, current: string | null): string | null {
  if (!row || !current || row.state === 'notStarted') return null;
  const from = row.base ? `Cloned from base v${row.base}.` : 'Base unknown.';
  switch (row.state) {
    case 'current': return row.base ? `Cloned from base v${row.base} (current).` : null;
    case 'updatesAtNextStart': return `${from} Base v${current} available: updates at its next start.`;
    case 'kept': return row.base ? `${from} Base v${current} available: kept on v${row.base}.` : `${from} Base v${current} available: kept.`;
    case 'older': case 'unknown': return `${from} Base v${current} available.`;
  }
  return null;
}

/** Why an answer didn't count. */
export function answerError(status: number | undefined, body: any): string {
  if (status === 404) return 'That workspace is gone.';
  if (status === 409) return 'No base image is on the server any more.';
  return (typeof body?.error === 'string' && body.error) || "The answer didn't reach the server.";
}

type Listener = () => void;

/** The base-image document of one server, kept fresh: read when the window
 *  connects, when a workspace is added, removed, started or stopped, and
 *  every few minutes; again after each answer. */
export class BaseImageWatch {
  doc: BaseDoc | null = null;
  /** false: the server has no such route (shows nothing). */
  supported: boolean | null = null;
  /** The notice put off for this key ("Later"). */
  laterKey = '';
  private listeners = new Set<Listener>();
  private sig = '';
  private timer: ReturnType<typeof setInterval> | null = null;
  private off: (() => void) | null = null;
  private inflight: Promise<void> | null = null;
  private again = false;

  constructor(private host: RemoteHost, private everyMs = 300_000) {}

  subscribe(l: Listener) {
    this.listeners.add(l);
    if (this.listeners.size === 1) this.start();
    return () => { this.listeners.delete(l); if (!this.listeners.size) this.stop(); };
  }
  /** Bumped at every change (a snapshot for useSyncExternalStore). */
  version = 0;
  private emit() { this.version++; for (const l of [...this.listeners]) l(); }

  private start() {
    this.off = this.host.onState(() => {
      const ws = this.host.state?.workspaces ?? [];
      const sig = ws.map(w => `${w.id}:${w.state ?? ''}`).sort().join(',');
      if (sig === this.sig) return;
      this.sig = sig;
      void this.refresh();
    });
    this.timer = setInterval(() => { void this.refresh(); }, this.everyMs);
    if (this.host.state) { this.sig = (this.host.state.workspaces ?? []).map(w => `${w.id}:${w.state ?? ''}`).sort().join(','); void this.refresh(); }
  }
  private stop() {
    this.off?.(); this.off = null;
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
  }

  /** Read it again (one at a time; a request meanwhile reads once more after). */
  refresh(): Promise<void> {
    if (this.inflight) { this.again = true; return this.inflight; }
    this.inflight = (async () => {
      do {
        this.again = false;
        const into: { status?: number } = {};
        let j: any = null;
        try { j = await this.host.request('GET', '/base-image', undefined, { allowError: true, statusInto: into }); }
        catch { continue; }   // unreachable: keep what we had
        const d = into.status && into.status >= 200 && into.status < 300 ? parseBaseDoc(j) : null;
        // Only a clear answer says the route's missing; a 5xx keeps what we had.
        if (d) { this.doc = d; this.supported = true; }
        else if (into.status === 404 || into.status === 400 || (into.status && into.status < 300)) { this.doc = null; this.supported = false; }
        this.emit();
      } while (this.again);
    })().finally(() => {
      this.inflight = null;
      // Asked for between the last read and here: read once more.
      if (this.again) void this.refresh();
    });
    return this.inflight;
  }

  /** Record Update (true) or Keep (false) for a workspace. Null: done; else why not. */
  async choose(id: string, update: boolean): Promise<string | null> {
    const into: { status?: number } = {};
    let j: any = null;
    try { j = await this.host.request('POST', `/base-image/workspaces/${seg(id)}`, { update }, { allowError: true, statusInto: into }); }
    catch { return answerError(undefined, null); }
    if (!into.status || into.status < 200 || into.status >= 300) { void this.refresh(); return answerError(into.status, j); }
    const row = parseRow(j?.workspace);
    if (row && this.doc) {
      this.doc = { current: str(j?.current) ?? this.doc.current, workspaces: this.doc.workspaces.map(w => (w.id === row.id ? row : w)) };
      this.emit();
    } else void this.refresh();   // taken, but no row came back: read it
    return null;
  }

  later() { this.laterKey = noticeKey(this.doc); this.emit(); }

  /** The notice to show, or null. */
  notice(): { current: string; rows: BaseRow[] } | null {
    if (!this.supported || !this.doc?.current) return null;
    const rows = undecided(this.doc);
    if (!rows.length || noticeKey(this.doc) === this.laterKey) return null;
    return { current: this.doc.current, rows };
  }
}

const watches = new WeakMap<RemoteHost, BaseImageWatch>();
export function baseImageWatch(host: RemoteHost): BaseImageWatch {
  let w = watches.get(host);
  if (!w) { w = new BaseImageWatch(host); watches.set(host, w); }
  return w;
}
