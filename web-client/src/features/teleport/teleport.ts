// Teleport (Teleport.swift, TeleportView.swift's TeleportModel): a session's
// branch, with its edits, copied to a workspace, where a fresh agent goes on
// with it. The session is in another workspace, or on a Mac or PC attached
// with Bromure Sidecar. Between two workspaces of one host, the host does all
// of it: this shows what the host answers and says what the user chose. To
// another server this client has open, it carries the package across
// (crossing.ts). No credential goes through the client either way.
//
// POST /agent-sessions/<id>/teleport {"op": ...}
//   plan    {required?: [ref]}                        -> TeleportPlan
//   copy    {to, item, from, name, title}             -> {ok}
//   context {}                                        -> {context}
//   start   {run, to, required, checked, message}     -> TeleportStatus
//   status  {run}                                     -> TeleportStatus
// A host that has it says `"teleport": true` in /state.
//
// To another server's workspace (crossing.ts), asked of the session's host:
//   pack    {run, required, checked}                  -> TeleportPack
//   block   {run, offset}                             -> {data}
//   drop    {run}                                     -> {ok}
// and of the other one, the run in the session's place in the path:
//   destinations {tool, needs: [Credential]}          -> {destinations}
//   arrive  {run, to, tool, needs, title, message}    -> TeleportStatus
//   put     {run, offset, data}                       -> {received}
//   install {run, sha256}                             -> TeleportStatus
//   drop, status
// A host that has these, and takes an attached machine's session, says
// `"teleportAcross": true`.

import type { AgentSession } from '../../core/remote/types';
import { isArchived, isSwitchboard } from '../sidebar/model';
import { crossings, forgetCrossing, startCrossing, type TeleportCrossing } from './crossing';

/** A credential's description, without anything of its secret: enough for
 *  another server to tell whether a workspace of its own has one like it. */
export interface TeleportNeed {
  kind: 'git' | 'docker' | 'manual' | 'database' | 'aws' | 'twilio' | 'linear' | 'digitalOcean';
  host?: string;
  name?: string;
  /** The variables the agent finds it in. */
  variables?: string[];
  hosts?: string[];
  paths?: string[];
  engine?: string;
  port?: number;
}
export interface TeleportCredential {
  id: string;
  title: string;
  /** What another server looks for among its own. */
  need?: TeleportNeed;
}
export interface TeleportMissing {
  id: string;
  title: string;
  /** The destination has none: the source's can be copied. Otherwise it has
   *  another one, to look at in its settings. */
  copies: boolean;
  /** The destination has none, and there's none to copy from here. */
  none?: boolean;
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
  /** The session's agent; undefined: a host that can't send to another server. */
  tool?: string;
  /** Its transfer under way, asked for earlier or elsewhere. */
  going?: TeleportStatus;
}
/** A package on its way out of the session's host. */
export interface TeleportPack {
  phase: 'waking' | 'packed' | 'failed';
  size: number;
  sha256: string;
  why?: string;
  /** `failed`: what the repository was found to need after all. */
  required?: string[];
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
const NEED_KINDS = ['git', 'docker', 'manual', 'database', 'aws', 'twilio', 'linear', 'digitalOcean'] as const;

function needFrom(o: Dict): TeleportNeed {
  const kind = str(o, 'kind') as TeleportNeed['kind'];
  if (!NEED_KINDS.includes(kind)) throw new Bad('kind');
  const n: TeleportNeed = { kind };
  const host = optional(o, 'host', str), name = optional(o, 'name', str), engine = optional(o, 'engine', str);
  const variables = optional(o, 'variables', strings), hosts = optional(o, 'hosts', strings), paths = optional(o, 'paths', strings);
  const port = optional(o, 'port', int);
  if (host !== undefined) n.host = host;
  if (name !== undefined) n.name = name;
  if (variables !== undefined) n.variables = variables;
  if (hosts !== undefined) n.hosts = hosts;
  if (paths !== undefined) n.paths = paths;
  if (engine !== undefined) n.engine = engine;
  if (port !== undefined) n.port = port;
  return n;
}

function credentialFrom(v: unknown): TeleportCredential {
  const c = obj(v);
  const need = optional(c, 'need', (o, k) => needFrom(obj(o[k])));
  return need ? { id: str(c, 'id'), title: str(c, 'title'), need } : { id: str(c, 'id'), title: str(c, 'title') };
}

function destinationFrom(v: unknown): TeleportDestination {
  const d = obj(v);
  return {
    id: uuid(d, 'id'), name: str(d, 'name'), memoryGB: int(d, 'memoryGB'), running: bool(d, 'running'),
    busy: int(d, 'busy'), open: int(d, 'open'), issue: optional(d, 'issue', str),
    missing: list(d, 'missing', m => {
      const c = obj(m);
      const none = optional(c, 'none', bool);
      return { id: str(c, 'id'), title: str(c, 'title'), copies: bool(c, 'copies'), ...(none !== undefined ? { none } : {}) };
    }),
  };
}

export function readPlan(json: unknown): TeleportPlan | null {
  try {
    const o = obj(json);
    return {
      from: str(o, 'from'),
      options: list(o, 'options', credentialFrom),
      required: strings(o, 'required'),
      checked: bool(o, 'checked'),
      destinations: list(o, 'destinations', destinationFrom),
      tool: optional(o, 'tool', str),
      going: optional(o, 'going', (g, k) => { const s = statusFrom(obj(g[k])); if (!s) throw new Bad(k); return s; }),
    };
  } catch { return null; }
}

export function readStatus(json: unknown): TeleportStatus | null {
  try { return statusFrom(obj(json)); } catch { return null; }
}

/** Another server's `destinations` answer. */
export function readDestinations(json: unknown): TeleportDestination[] | null {
  try { return list(obj(json), 'destinations', destinationFrom); } catch { return null; }
}

/** As Codable reads it: `size` and `sha256` have defaults there, and are
 *  still required (only optionals may be missing). */
export function readPack(json: unknown): TeleportPack | null {
  try {
    const o = obj(json);
    const phase = str(o, 'phase');
    if (phase !== 'waking' && phase !== 'packed' && phase !== 'failed') return null;
    return {
      phase, size: int(o, 'size'), sha256: str(o, 'sha256'),
      why: optional(o, 'why', str), required: optional(o, 'required', strings),
    };
  } catch { return null; }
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
const newRunID = () => crypto.randomUUID().toUpperCase();

/** RemoteHostController.teleports(_:): the host does it, and `s` is a
 *  workspace's session, or an attached machine's on a host that takes one
 *  (`teleportAcross`). */
export function teleports(state: unknown, s: AgentSession): boolean {
  const st = state as { teleport?: unknown; teleportAcross?: unknown; workspaces?: { id: string; hostKind?: unknown }[] } | null | undefined;
  if (st?.teleport !== true || isArchived(s) || isSwitchboard(s)) return false;
  return st.teleportAcross === true || !(st.workspaces ?? []).some(w => w.id === s.profileID && w.hostKind === 'agent-host');
}

/** Whether a host takes another server's session (and can carry one out). */
export const teleportsAcross = (state: unknown) => (state as { teleportAcross?: unknown } | null | undefined)?.teleportAcross === true;

/** Another server this client is connected to, as a place to teleport to
 *  (TeleportCrossing.swift's TeleportServer). */
export interface TeleportServer {
  id: string;
  name: string;
  /** POST /agent-sessions/<run>/teleport there; null: no answer. */
  request: (run: string, body: Dict) => Promise<Dict | null>;
  /** Show the session it started. */
  open: (session: string) => void;
  settings: (workspace: string, fix: TeleportFix) => void;
}

/** A workspace, picked: its id, or on another server `<server>\n<id>`. */
export const placeKey = (server: string | null, id: string) => (server == null ? id : server + '\n' + id);
function place(key: string): { server: string | null; id: string } {
  const i = key.indexOf('\n');
  return i < 0 ? { server: null, id: key } : { server: key.slice(0, i), id: key.slice(i + 1) };
}

// ── The model ──

/** What to open in a destination's settings. */
export type TeleportFix = 'models' | 'credentials';

export const NO_ANSWER = 'The host didn’t answer.';
export const NO_ANSWER_RETRYING = 'The host didn’t answer. Trying again…';

export interface TeleportSnapshot {
  plan: TeleportPlan | null;
  required: ReadonlySet<string>;
  /** The other servers' workspaces, as last heard (those with any). */
  away: { server: TeleportServer; destinations: TeleportDestination[] }[];
  /** placeKey of the one picked. */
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
  /** The session, and the other servers connected to now (both or neither):
   *  where it can go across. */
  session?: string;
  others?: () => TeleportServer[];
  /** For tests. */
  sleep?: (ms: number) => Promise<void>;
  newRun?: () => string;
}

export class TeleportModel {
  private snap: TeleportSnapshot = { plan: null, required: new Set(), away: [], picked: null, handoff: '', note: null, status: null, reading: false };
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
  /** To another server: carried by this client. */
  private get crossing(): TeleportCrossing | undefined { return this.deps.session ? crossings.get(this.deps.session) : undefined; }
  get crosses() { return this.crossing != null; }
  private others(): TeleportServer[] { return this.deps.session ? this.deps.others?.() ?? [] : []; }

  private at(key: string | null): TeleportDestination | undefined {
    if (key == null) return undefined;
    const p = place(key);
    const list = p.server == null ? this.snap.plan?.destinations : this.snap.away.find(a => a.server.id === p.server)?.destinations;
    return list?.find(d => d.id === p.id);
  }
  get destination(): TeleportDestination | undefined {
    const d = this.at(this.snap.picked);
    return d && isReady(d) ? d : undefined;
  }
  /** The other server picked. */
  get server(): TeleportServer | undefined {
    const key = this.snap.picked;
    const s = key == null ? null : place(key).server;
    return s == null ? undefined : this.snap.away.find(a => a.server.id === s)?.server;
  }
  /** Where the one under way goes. */
  get goingTo(): string {
    const c = this.crossing;
    if (c) return c.destination;
    const to = this.snap.status?.to;
    return to ? this.snap.plan?.destinations.find(d => d.id === to)?.name ?? '' : '';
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
    const c = this.crossing;
    if (this.snap.status == null && c && !isOver(c.status)) this.set({ status: c.status });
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
      if (p.destinations.length === 1 && ready.length && (p.tool == null || !this.others().length)) next.picked = ready[0].id;
    }
    if (!samePlan(p, this.snap.plan)) next.plan = p;
    // Closed while it copied, or begun on another device: show it.
    if (this.snap.status == null && p.going) next.status = p.going;
    this.set(next);
    await this.loadAway(p);
    if (this.snap.picked != null && !this.destination) this.set({ picked: null });
  }

  /** The other servers' workspaces: each when it answers; one that doesn't
   *  holds none of the others up. */
  private async loadAway(p: TeleportPlan) {
    const tool = p.tool;
    if (tool == null) return;
    const servers = this.others();
    const gone = this.snap.away.filter(a => !servers.some(s => s.id === a.server.id));
    if (gone.length) this.set({ away: this.snap.away.filter(a => !gone.includes(a)) });
    const needs = p.options.filter(o => this.snap.required.has(o.id));
    await Promise.all(servers.map(async s => {
      const list = readDestinations(await s.request(newRunID(), { op: 'destinations', tool, needs }));
      if (!list) return;
      const away = [...this.snap.away];
      const i = away.findIndex(a => a.server.id === s.id);
      if (i >= 0) {
        if (JSON.stringify(away[i].destinations) === JSON.stringify(list)) return;
        away[i] = { server: s, destinations: list };
      } else {
        if (!list.length) return;
        away.push({ server: s, destinations: list });
        away.sort((a, b) => a.server.name.localeCompare(b.server.name, undefined, { numeric: true }));
      }
      this.set({ away });
    }));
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
    if (this.snap.note == null && this.snap.plan?.destinations.find(x => x.id === d.id && isReady(x))) this.set({ picked: placeKey(null, d.id) });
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
    const server = this.server, session = this.deps.session, plan = this.snap.plan;
    if (server && session && plan?.tool != null) {
      this.set({ note: null });
      const c = startCrossing(session, {
        source: body => this.deps.request(body), server, to: d, tool: plan.tool,
        needs: plan.options.filter(o => this.snap.required.has(o.id)), required: sorted(this.snap.required),
        checked: this.checked, title: this.title, message: this.snap.handoff, run: this.newRun(), sleep: this.deps.sleep,
      });
      this.set({ status: c.status });
      return;
    }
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
    const c = this.crossing, session = this.deps.session;
    if (c && session) {
      if (c.status !== this.snap.status) this.set({ status: c.status });
      if (!isOver(c.status)) return;
      forgetCrossing(session);
      const s = c.status;
      if (s.required) { this.set({ required: new Set([...this.snap.required, ...s.required]) }); this.checked = true; }
      if (s.phase === 'failed') this.failed(s.why ?? '');
      if (s.session) c.server.open(s.session);
      return;
    }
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
  show(plan: TeleportPlan, picked: string | null, handoff: string, status: TeleportStatus | null,
       away: TeleportSnapshot['away'] = []) {
    this.set({ plan, required: new Set(plan.required), picked, handoff, status, away });
  }
}
