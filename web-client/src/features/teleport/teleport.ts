// Teleport (Teleport.swift, TeleportView.swift's TeleportModel): a session's
// branch, with its edits, copied to another of the host's workspaces, where a
// fresh agent goes on with it. The host does all of it; this shows what the
// host answers and says what the user chose. No repository data and no
// credential goes through the client.
//
// POST /agent-sessions/<id>/teleport {"op": ...}
//   plan    {required?: [ref]}                        -> TeleportPlan
//   copy    {to, item, from, name, title}             -> {ok}
//   context {}                                        -> {context}
//   start   {run, to, required, checked, message}     -> TeleportStatus
//   status  {run}                                     -> TeleportStatus
// A host that has it says `"teleport": true` in /state.

import type { AgentSession } from '../../core/remote/types';
import { isArchived, isSwitchboard } from '../sidebar/model';

export interface TeleportCredential { id: string; title: string }
export interface TeleportMissing {
  id: string;
  title: string;
  /** The destination has none: the source's can be copied. Otherwise it has
   *  another one, to look at in its settings. */
  copies: boolean;
}
export interface TeleportDestination {
  id: string;
  name: string;
  memoryGB: number;
  running: boolean;
  /** Agents at work there, and sessions open. */
  busy: number;
  open: number;
  /** Why its agent couldn't start there. */
  issue?: string;
  missing: TeleportMissing[];
}
export interface TeleportPlan {
  /** The source workspace's name. */
  from: string;
  /** What the source has that a destination could need. */
  options: TeleportCredential[];
  /** What the new session is taken to need (ids of `options`). */
  required: string[];
  /** The repository's remotes were read for `required`; false: its
   *  workspace is asleep, and they're read once it's up. */
  checked: boolean;
  destinations: TeleportDestination[];
  /** Its transfer under way, asked for earlier or elsewhere. */
  going?: TeleportStatus;
}
export type TeleportPhase = 'waking' | 'copying' | 'done' | 'failed';
export interface TeleportStatus {
  run: string;
  to: string;
  phase: TeleportPhase;
  percent: number;
  /** `done`: the session it started there. */
  session?: string;
  /** `failed`: why. */
  why?: string;
  /** `failed`: what it was found to need after all. */
  required?: string[];
}

// ── The wire, read as Swift's Codable reads it: every field there, of its
// type; only the optional ones may be missing (or null). ──

type Dict = Record<string, unknown>;
const isDict = (v: unknown): v is Dict => typeof v === 'object' && v !== null && !Array.isArray(v);
const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
class Bad extends Error {}
const str = (o: Dict, k: string): string => { const v = o[k]; if (typeof v !== 'string') throw new Bad(k); return v; };
const bool = (o: Dict, k: string): boolean => { const v = o[k]; if (typeof v !== 'boolean') throw new Bad(k); return v; };
const int = (o: Dict, k: string): number => { const v = o[k]; if (typeof v !== 'number' || !Number.isSafeInteger(v)) throw new Bad(k); return v; };
const uuid = (o: Dict, k: string): string => { const v = str(o, k); if (!UUID_RE.test(v)) throw new Bad(k); return v.toUpperCase(); };
const optional = <T>(o: Dict, k: string, read: (o: Dict, k: string) => T): T | undefined => (o[k] == null ? undefined : read(o, k));
const list = <T>(o: Dict, k: string, each: (v: unknown) => T): T[] => { const v = o[k]; if (!Array.isArray(v)) throw new Bad(k); return v.map(each); };
const obj = (v: unknown): Dict => { if (!isDict(v)) throw new Bad('object'); return v; };
const strings = (o: Dict, k: string) => list(o, k, v => { if (typeof v !== 'string') throw new Bad(k); return v; });

export function readPlan(json: unknown): TeleportPlan | null {
  try {
    const o = obj(json);
    return {
      from: str(o, 'from'),
      options: list(o, 'options', v => { const c = obj(v); return { id: str(c, 'id'), title: str(c, 'title') }; }),
      required: strings(o, 'required'),
      checked: bool(o, 'checked'),
      destinations: list(o, 'destinations', v => {
        const d = obj(v);
        return {
          id: uuid(d, 'id'), name: str(d, 'name'), memoryGB: int(d, 'memoryGB'), running: bool(d, 'running'),
          busy: int(d, 'busy'), open: int(d, 'open'), issue: optional(d, 'issue', str),
          missing: list(d, 'missing', m => { const c = obj(m); return { id: str(c, 'id'), title: str(c, 'title'), copies: bool(c, 'copies') }; }),
        };
      }),
      going: optional(o, 'going', (g, k) => { const s = statusFrom(obj(g[k])); if (!s) throw new Bad(k); return s; }),
    };
  } catch { return null; }
}

export function readStatus(json: unknown): TeleportStatus | null {
  try { return statusFrom(obj(json)); } catch { return null; }
}

/** Throws on a missing or mistyped field; null: a phase it doesn't know. */
function statusFrom(o: Dict): TeleportStatus | null {
  const phase = str(o, 'phase');
  if (phase !== 'waking' && phase !== 'copying' && phase !== 'done' && phase !== 'failed') return null;
  return {
    run: uuid(o, 'run'), to: uuid(o, 'to'), phase, percent: int(o, 'percent'),
    session: optional(o, 'session', uuid), why: optional(o, 'why', str), required: optional(o, 'required', strings),
  };
}

export const isReady = (d: TeleportDestination) => d.issue == null && d.missing.length === 0;
export const score = (d: TeleportDestination) => Math.min(d.memoryGB, 32) + (d.running ? 8 : 0) - d.busy * 16 - d.open;
export const isOver = (s: TeleportStatus) => s.phase === 'done' || s.phase === 'failed';

/** The ready ones, the best first. */
export function ranked(list: TeleportDestination[]): TeleportDestination[] {
  return list.filter(isReady).sort((a, b) => {
    const sa = score(a), sb = score(b);
    if (sa !== sb) return sb - sa;
    const ia = a.id.toUpperCase(), ib = b.id.toUpperCase();
    return ia < ib ? -1 : ia > ib ? 1 : 0;
  });
}

const samePlan = (a: TeleportPlan | null, b: TeleportPlan | null) => JSON.stringify(a) === JSON.stringify(b);
const sameSet = (a: ReadonlySet<string>, b: ReadonlySet<string>) => a.size === b.size && [...a].every(x => b.has(x));
const sorted = (s: ReadonlySet<string>) => [...s].sort();

/** RemoteHostController.teleports(_:): the host does it, and `s` is a
 *  workspace's session, not a plain machine's. */
export function teleports(state: unknown, s: AgentSession): boolean {
  const st = state as { teleport?: unknown; workspaces?: { id: string; hostKind?: unknown }[] } | null | undefined;
  if (st?.teleport !== true || isArchived(s) || isSwitchboard(s)) return false;
  return !(st.workspaces ?? []).some(w => w.id === s.profileID && w.hostKind === 'agent-host');
}

// ── The model ──

/** What to open in a destination's settings. */
export type TeleportFix = 'models' | 'credentials';

export const NO_ANSWER = 'The host didn’t answer.';
export const NO_ANSWER_RETRYING = 'The host didn’t answer. Trying again…';

export interface TeleportSnapshot {
  plan: TeleportPlan | null;
  required: ReadonlySet<string>;
  picked: string | null;
  handoff: string;
  note: string | null;
  status: TeleportStatus | null;
  reading: boolean;
}

export interface TeleportDeps {
  /** One call to the host (POST …/teleport); null: no answer. */
  request: (body: Dict) => Promise<Dict | null>;
  /** Show the session it started. */
  open: (session: string) => void;
  /** Open a destination's settings. */
  settings: (workspace: string, fix: TeleportFix) => void;
  /** For tests. */
  sleep?: (ms: number) => Promise<void>;
  newRun?: () => string;
}

export class TeleportModel {
  private snap: TeleportSnapshot = { plan: null, required: new Set(), picked: null, handoff: '', note: null, status: null, reading: false };
  private listeners = new Set<() => void>();
  private checked = false;
  private following = 0;
  private sleep: (ms: number) => Promise<void>;
  private newRun: () => string;

  constructor(readonly title: string, readonly agent: string, private deps: TeleportDeps) {
    this.sleep = deps.sleep ?? (ms => new Promise(r => setTimeout(r, ms)));
    this.newRun = deps.newRun ?? (() => crypto.randomUUID().toUpperCase());
  }

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  get = () => this.snap;
  private set(p: Partial<TeleportSnapshot>) {
    this.snap = { ...this.snap, ...p };
    for (const l of [...this.listeners]) l();
  }

  get running() { return this.snap.status != null && !isOver(this.snap.status); }
  get destination(): TeleportDestination | undefined {
    return this.snap.plan?.destinations.find(d => d.id === this.snap.picked && isReady(d));
  }
  get best(): string | null {
    const r = ranked(this.snap.plan?.destinations ?? []);
    return r.length > 1 ? r[0].id : null;
  }
  settings(workspace: string, fix: TeleportFix) { this.deps.settings(workspace, fix); }

  pick(id: string) { this.set({ picked: id }); }
  setHandoff(text: string) { this.set({ handoff: text }); }

  /** While the window is open: the plan (settings change meanwhile, a
   *  workspace wakes), or the transfer. The returned function stops it. */
  follow(): () => void {
    const me = ++this.following;
    const live = () => this.following === me;
    (async () => {
      while (live()) {
        if (this.running) await this.followRun(); else await this.load();
        if (!live()) return;
        await this.sleep(this.running ? 700 : this.snap.plan == null ? 2000 : 5000);
      }
    })();
    return () => { if (this.following === me) this.following++; };
  }

  async load() {
    const asked = new Set(this.snap.required), first = this.snap.plan == null;
    const r = await this.deps.request(first ? { op: 'plan' } : { op: 'plan', required: sorted(asked) });
    if (!r) {
      if (first) this.set({ note: NO_ANSWER_RETRYING });
      return;
    }
    const p = readPlan(r);
    if (!p) {
      if (first) this.set({ note: typeof r.error === 'string' ? r.error : null });
      return;
    }
    // Something was ticked while it was on its way: the next one says.
    if (first ? this.snap.plan != null : !sameSet(this.snap.required, asked)) return;
    const next: Partial<TeleportSnapshot> = {};
    if (first) {
      next.required = new Set(p.required);
      this.checked = p.checked;
      next.note = null;
      // One place to go: nothing to choose.
      const ready = p.destinations.filter(isReady);
      if (p.destinations.length === 1 && ready.length) next.picked = ready[0].id;
    }
    if (!samePlan(p, this.snap.plan)) next.plan = p;
    // Closed while it copied, or begun on another device: show it.
    if (this.snap.status == null && p.going) next.status = p.going;
    const picked = next.picked !== undefined ? next.picked : this.snap.picked;
    if (picked != null && p.destinations.find(d => d.id === picked && isReady(d)) == null) next.picked = null;
    this.set(next);
  }

  need(id: string, on: boolean) {
    const required = new Set(this.snap.required);
    if (on) required.add(id); else required.delete(id);
    this.set({ required });
    void this.load();
  }

  async copy(c: TeleportMissing, d: TeleportDestination) {
    const from = this.snap.plan?.from;
    if (from == null) return;
    const r = await this.deps.request({ op: 'copy', to: d.id, item: c.id, from, name: d.name, title: c.title });
    const note = r == null ? NO_ANSWER : typeof r.error === 'string' ? r.error : null;
    this.set({ note });
    await this.load();
    if (this.snap.note == null && this.snap.plan?.destinations.find(x => x.id === d.id && isReady(x))) this.set({ picked: d.id });
  }

  async addContext() {
    this.set({ reading: true });
    try {
      const r = await this.deps.request({ op: 'context' });
      const text = r?.context;
      if (typeof text !== 'string') {
        this.set({ note: typeof r?.error === 'string' ? r.error : NO_ANSWER });
        return;
      }
      const h = this.snap.handoff;
      this.set({ note: null, handoff: h + (h ? '\n\n' : '') + 'Prior conversation for context:\n' + text });
    } finally {
      this.set({ reading: false });
    }
  }

  async start() {
    const d = this.destination;
    if (!d || this.running) return;
    const run = this.newRun();
    this.set({ note: null, status: { run, to: d.id, phase: 'waking', percent: 0 } });
    const body = { op: 'start', run, to: d.id, required: sorted(this.snap.required), checked: this.checked, message: this.snap.handoff };
    // The same run each time: a lost answer doesn't start it twice.
    for (let i = 0; i < 3; i++) {
      const r = await this.deps.request(body);
      if (r) { this.take(r); return; }
      await this.sleep(1000);
    }
    this.failed(NO_ANSWER);
  }

  private async followRun() {
    const run = this.snap.status?.run;
    if (!run) return;
    const r = await this.deps.request({ op: 'status', run });
    if (!r) return;
    // Not begun yet: `start` is still on its way.
    if (r.error === 'unknown run' && this.snap.status?.phase === 'waking') return;
    this.take(r);
  }

  private take(r: Dict) {
    if (!this.running) return;
    const s = readStatus(r);
    if (!s) { this.failed(typeof r.error === 'string' ? r.error : NO_ANSWER); return; }
    const next: Partial<TeleportSnapshot> = { status: s };
    if (s.required) { next.required = new Set([...this.snap.required, ...s.required]); this.checked = true; }
    this.set(next);
    if (s.phase === 'failed') this.failed(s.why ?? '');
    if (s.phase === 'done' && s.session) this.deps.open(s.session);
  }

  private failed(why: string) {
    this.set({ status: null, note: why });
    void this.load();
  }

  /** For the pictures. */
  show(plan: TeleportPlan, picked: string | null, handoff: string, status: TeleportStatus | null) {
    this.set({ plan, required: new Set(plan.required), picked, handoff, status });
  }
}
