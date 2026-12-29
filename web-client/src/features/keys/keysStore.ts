// A workspace's keys as its server tells them (GET/POST /profiles/{id}/keys,
// session-keys.md). Loaded when a session is shown, when the panel opens and
// after a change: never polled. The answers never carry a secret; what's sent
// carries them only in the request body, never in a log, a stored value or an
// error text.

import type { RemoteHost } from '../../core/remote/host';
import type { KeyKind, NewKey } from './pasteReader';

export interface SessionKey { ref: string; kind: KeyKind; title: string; hosts: string[]; asks: boolean; removable: boolean }
export interface KeyOffer { from: string; workspace: string; ref: string; kind: KeyKind; title: string }
export interface KeysAnswer { ok: true; name: string; running: boolean; restart: boolean; keys: SessionKey[]; offers: KeyOffer[]; added?: string[] }

export type KeysState =
  | { k: 'loading' }
  | { k: 'absent' }                 // 404: unknown workspace, or an older server: no pill
  | { k: 'failed' }                 // not reachable now: the pill stays as it was, or isn't shown
  | { k: 'ok'; data: KeysAnswer; later: boolean };   // later: "Later" on its restart banner (SessionKeysModel.later)

/** A change's outcome. */
export type ChangeResult =
  | { k: 'ok'; data: KeysAnswer; added: string[] }
  | { k: 'exists'; titles: string[] }        // 409: nothing saved; Replace sends it again with replace:true
  | { k: 'error'; message: string };         // 400 (all or nothing) or the link

const seg = (s: string) => encodeURIComponent(s);
const ERR_SECRETLESS = 'The server didn’t answer. Check the connection and try again.';

function asAnswer(j: any): KeysAnswer | null {
  if (!j || j.ok !== true || !Array.isArray(j.keys)) return null;
  return {
    ok: true, name: String(j.name ?? ''), running: !!j.running, restart: !!j.restart,
    keys: j.keys.map((k: any) => ({ ref: String(k.ref), kind: k.kind, title: String(k.title ?? ''), hosts: Array.isArray(k.hosts) ? k.hosts.map(String) : [],
                                    asks: !!k.asks, removable: !!k.removable })),
    offers: (Array.isArray(j.offers) ? j.offers : []).slice(0, 6).map((o: any) => ({ from: String(o.from), workspace: String(o.workspace ?? ''), ref: String(o.ref),
                                                                                 kind: o.kind, title: String(o.title ?? '') })),
    ...(Array.isArray(j.added) ? { added: j.added.map(String) } : {}),
  };
}

export class KeysStore {
  private st: KeysState = { k: 'loading' };
  private listeners = new Set<() => void>();
  private gen = 0;
  private loaded = false;

  constructor(private host: RemoteHost, readonly profileID: string) {}

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  snapshot = () => this.st;
  private set(s: KeysState) { this.st = s; for (const l of [...this.listeners]) l(); }
  /** A new answer; "Later" holds while a restart is still due. */
  private ok(data: KeysAnswer) { this.set({ k: 'ok', data, later: data.restart && this.st.k === 'ok' && this.st.later }); }
  /** "Later" on the restart banner: this workspace's, until it restarts. */
  putOff() { if (this.st.k === 'ok' && !this.st.later) this.set({ ...this.st, later: true }); }

  /** Once per store unless `again` (the panel opening, after a change). */
  async load(again = false): Promise<void> {
    if (this.loaded && !again) return;
    this.loaded = true;
    const g = ++this.gen;
    const into: { status?: number } = {};
    try {
      const j = await this.host.request<any>('GET', `/profiles/${seg(this.profileID)}/keys`, undefined, { allowError: true, statusInto: into, timeoutMs: 15_000 });
      if (g !== this.gen) return;
      if (into.status === 404) { this.set({ k: 'absent' }); return; }
      const a = asAnswer(j);
      if (a) this.ok(a);
      else if (this.st.k !== 'ok') this.set({ k: 'failed' });
    } catch {
      if (g === this.gen && this.st.k !== 'ok') this.set({ k: 'failed' });
    }
  }

  private async post(body: Record<string, unknown>): Promise<ChangeResult> {
    const g = ++this.gen;
    const into: { status?: number } = {};
    let j: any;
    try {
      j = await this.host.request<any>('POST', `/profiles/${seg(this.profileID)}/keys`, body, { allowError: true, statusInto: into, timeoutMs: 30_000 });
    } catch {
      // The link: whether it was saved isn't known — read it again.
      void this.load(true);
      return { k: 'error', message: ERR_SECRETLESS };
    }
    const a = asAnswer(j);
    if (a && into.status && into.status < 300) {
      if (g === this.gen) this.ok(a);
      else void this.load(true);   // asked meanwhile, perhaps answered from before the change
      return { k: 'ok', data: a, added: a.added ?? [] };
    }
    if (into.status === 409 && Array.isArray(j?.exists)) return { k: 'exists', titles: j.exists.map(String) };
    if (into.status === 404) { this.set({ k: 'absent' }); return { k: 'error', message: 'This server doesn’t keep keys for this workspace.' }; }
    return { k: 'error', message: typeof j?.error === 'string' && j.error ? j.error : ERR_SECRETLESS };
  }

  add(keys: NewKey[], replace = false) { return this.post({ op: 'add', keys, replace }); }
  copy(offer: KeyOffer) { return this.post({ op: 'copy', from: offer.from, ref: offer.ref }); }
  remove(ref: string) { return this.post({ op: 'remove', ref }); }
  /** Undo of an add: each ref it added goes. */
  async undo(refs: string[]): Promise<ChangeResult | null> {
    let last: ChangeResult | null = null;
    for (const ref of refs) { last = await this.remove(ref); if (last.k !== 'ok') break; }
    return last;
  }
}

const stores = new WeakMap<RemoteHost, Map<string, KeysStore>>();
/** One store per workspace of a host: the pill and the panel share it. */
export function keysStore(host: RemoteHost, profileID: string): KeysStore {
  let m = stores.get(host);
  if (!m) stores.set(host, m = new Map());
  let s = m.get(profileID);
  if (!s) m.set(profileID, s = new KeysStore(host, profileID));
  return s;
}
