// What the agents a session started are doing (Subagents.swift): every
// coding agent keeps its subagents' own records on disk, each in its own
// way. A small reader on the machine (SUBAGENT_READER_PYTHON, the Mac's own
// script byte for byte) turns any of them into one shape; the chat shows it
// (SubagentsPanel).

import type { TranscriptItem } from '../transcript/types';
import { shellQuote } from '../transcript/guestCommands';
import { grokDisplayName } from '../transcript/parse';
import { category as activityCategory, categoryDoing, humanTool, isHostAside, type Category } from './rows';
import { DecisionInboxModel } from '../../inbox/model';
import { SUBAGENT_READER_PYTHON } from './subagentReader';

export type SubagentState = 'running' | 'done' | 'failed' | 'cancelled' | 'stopped';
const STATES: readonly SubagentState[] = ['running', 'done', 'failed', 'cancelled', 'stopped'];

export interface SubagentStep {
  tool: string;
  detail: string;
  /** `detail` is the agent's own words for the step, not its input. */
  worded: boolean;
  running: boolean;
  failed: boolean;
}

/** One agent another one started. */
export interface Subagent {
  id: string;
  /** The subagent that started it; empty: the session's own agent. */
  parent: string;
  title: string;
  kind: string;
  model: string;
  state: SubagentState;
  /** ms since epoch, on the machine's clock. */
  start?: number;
  end?: number;
  tokens: number;
  calls: number;
  /** The last thing it said: once done, its answer. */
  text: string;
  error: string;
  /** The latest steps, oldest first. */
  steps: SubagentStep[];
  /** The reader's checksum of all this. */
  sum: string;
}

type Dict = Record<string, unknown>;
const isDict = (v: unknown): v is Dict => typeof v === 'object' && v !== null && !Array.isArray(v);
const has = (o: Dict, k: string) => Object.prototype.hasOwnProperty.call(o, k);

export function newSubagent(id: string, title: string): Subagent {
  return { id, parent: '', title, kind: '', model: '', state: 'running', tokens: 0, calls: 0, text: '', error: '', steps: [], sum: '' };
}

/** Subagent.init(_:): what the machine says, taken with care. */
export function subagentFrom(v: unknown): Subagent | null {
  if (!isDict(v)) return null;
  const o = v;
  const id = typeof o.id === 'string' ? o.id : '';
  if (!id) return null;
  const text = (k: string) => (typeof o[k] === 'string' ? o[k] as string : '');
  const date = (k: string) => {
    const ms = o[k];
    return typeof ms === 'number' && ms > 0 && ms < 1e14 ? ms : undefined;
  };
  const count = (k: string) => {
    const n = o[k];
    return typeof n === 'number' && n > 0 ? Math.trunc(Math.min(n, 1e12)) : 0;
  };
  const st = text('state') as SubagentState;
  const raw = o.steps;
  // `as? [[String: Any]]`: all of them objects, or none.
  const steps = Array.isArray(raw) && raw.every(isDict) ? raw as Dict[] : [];
  return {
    id, parent: text('parent'), title: text('title'), kind: text('kind'), model: text('model'),
    state: STATES.includes(st) ? st : 'stopped',
    start: date('start'), end: date('end'),
    tokens: count('tokens'), calls: count('calls'),
    text: text('text'), error: text('error'), sum: text('sum'),
    steps: steps.map(s => ({
      tool: typeof s.n === 'string' ? s.n : '', detail: typeof s.d === 'string' ? s.d : '',
      worded: has(s, 'h'), running: has(s, 'r'), failed: has(s, 'e'),
    })),
  };
}

export function sameSubagent(a: Subagent, b: Subagent): boolean {
  if (a.id !== b.id || a.parent !== b.parent || a.title !== b.title || a.kind !== b.kind || a.model !== b.model
      || a.state !== b.state || a.start !== b.start || a.end !== b.end || a.tokens !== b.tokens || a.calls !== b.calls
      || a.text !== b.text || a.error !== b.error || a.sum !== b.sum || a.steps.length !== b.steps.length) return false;
  return a.steps.every((s, i) => {
    const t = b.steps[i];
    return s.tool === t.tool && s.detail === t.detail && s.worded === t.worded && s.running === t.running && s.failed === t.failed;
  });
}
export const sameSubagents = (a: Subagent[], b: Subagent[]) => a.length === b.length && a.every((x, i) => sameSubagent(x, b[i]));

/** Seconds it has taken, or took. `now`: ms, on the machine's clock. */
export function elapsed(a: Subagent, now: number): number {
  if (a.start == null) return 0;
  return Math.max(0, ((a.end ?? now) - a.start) / 1000);
}

/** In the order they're drawn, each under the one that started it. */
export function subagentTree(agents: Subagent[]): { agent: Subagent; depth: number }[] {
  const ids = new Set(agents.map(a => a.id));
  const under = new Map<string, Subagent[]>();
  for (const a of agents) {
    const k = ids.has(a.parent) && a.parent !== a.id ? a.parent : '';
    const l = under.get(k);
    if (l) l.push(a); else under.set(k, [a]);
  }
  const out: { agent: Subagent; depth: number }[] = [];
  const seen = new Set<string>();
  const add = (id: string, depth: number) => {
    for (const a of under.get(id) ?? []) {
      if (seen.has(a.id)) continue;
      seen.add(a.id);
      out.push({ agent: a, depth });
      add(a.id, Math.min(depth + 1, 3));
    }
  };
  add('', 0);
  // A ring of parents (records nobody should trust) still shows.
  for (const a of agents) if (!seen.has(a.id)) { seen.add(a.id); out.push({ agent: a, depth: 0 }); }
  return out;
}

/** When the user last spoke, by the conversation's own record (ms). */
export function lastPrompt(items: TranscriptItem[]): number | undefined {
  for (let i = items.length - 1; i >= 0; i--) {
    const k = items[i].kind;
    if (k.t === 'userText' && items[i].timestamp != null && !isHostAside(k.text)) return items[i].timestamp;
  }
  return undefined;
}

/** The ones worth a place above the composer: at work, or started or
 *  finished since the user last spoke. */
export function currentSubagents(agents: Subagent[], since: number | undefined): Subagent[] {
  if (since == null) return agents.filter(a => a.state === 'running');
  return agents.filter(a => a.state === 'running' || (a.end ?? a.start ?? -Infinity) >= since);
}

// ── The reader on the machine (SubagentReader) ──────────────────────────

export const SUBAGENT_AGENTS: ReadonlySet<string> = new Set(['claude', 'codex', 'grok', 'kimi', 'omp', 'hermes', 'muse']);

/** The tools that start a subagent, or wake one, whichever agent's. */
export function startsSubagent(tool: string): boolean {
  switch (tool.toLowerCase()) {
    case 'task': case 'agent': case 'subagent': case 'workflow': case 'agentswarm': case 'sendmessage': case 'spawn_agent':
    case 'followup_task': case 'send_input': case 'resume_agent': case 'spawn_subagent': case 'subagent_spawn': case 'delegate_task':
      return true;
    default: return false;
  }
}

/** FNV-1a 64 over the script's UTF-8, as SubagentReader.name. */
function fnv1a64(s: string): string {
  let h = 0xcbf29ce484222325n;
  for (const b of new TextEncoder().encode(s)) h = ((h ^ BigInt(b)) * 0x100000001b3n) & 0xffffffffffffffffn;
  return h.toString(16);
}

/** The script's name on the machine: a new version is a new file. The Mac
 *  names it the same, so the two clients share one copy. */
export const SUBAGENT_READER_NAME = 'bromure-subagents-' + fnv1a64(SUBAGENT_READER_PYTHON) + '.py';

/** Asks the machine. The script itself (30 KB) travels only when the
 *  machine says it hasn't got it: this is asked every couple of seconds. */
export function subagentCommand(agent: string, transcript: string, started: number, held: Subagent[], script: boolean): string | null {
  if (!SUBAGENT_AGENTS.has(agent) || !transcript) return null;
  // A Mac without developer tools has a python3 that only offers to
  // install them, in a window.
  let cmd = "if [ \"$(uname)\" = Darwin ] && [ \"$(command -v python3)\" = /usr/bin/python3 ] "
    + "&& ! xcode-select -p >/dev/null 2>&1; then exit 0; fi; "
    + "s=\"$HOME/.bromure/" + SUBAGENT_READER_NAME + "\"; ";
  if (script) {
    cmd += "mkdir -p \"$HOME/.bromure\" && cat > \"$s.$$\" <<'BROMURE_PY' && mv -f \"$s.$$\" \"$s\"\n"
      + SUBAGENT_READER_PYTHON + "\nBROMURE_PY\n";
  } else {
    cmd += "[ -s \"$s\" ] || { echo send; exit 0; }; ";
  }
  const sums = held.filter(a => a.sum && !a.id.includes(',')).map(a => a.id + '=' + a.sum);
  return cmd + "python3 -I \"$s\" " + agent + ' ' + shellQuote(transcript) + ' ' + Math.trunc(started) + ' ' + shellQuote(sums.join(','));
}

export type SubagentReply =
  | { t: 'agents'; agents: Subagent[]; /** ms, the machine's clock */ now: number }
  | { t: 'send' }
  | { t: 'nothing' };

export function parseSubagents(out: string, held: Subagent[]): SubagentReply {
  const line = out.trim();
  if (line === 'send') return { t: 'send' };
  let o: unknown;
  try { o = JSON.parse(line); } catch { return { t: 'nothing' }; }
  if (!isDict(o) || !Array.isArray(o.agents) || !o.agents.every(isDict)) return { t: 'nothing' };
  const have = new Map<string, Subagent>();
  for (const a of held) if (!have.has(a.id)) have.set(a.id, a);
  const ms = typeof o.now === 'number' ? o.now : 0;
  const agents: Subagent[] = [];
  for (const a of o.agents as Dict[]) {
    const x = has(a, 'same') ? have.get(typeof a.id === 'string' ? a.id : '') : subagentFrom(a);
    if (x) agents.push(x);
  }
  return { t: 'agents', agents, now: ms > 0 && ms < 1e14 ? ms : Date.now() };
}

// ── A chat's subagents, read again as often as they can have changed ────

export type SubagentExec = (command: string, timeout: number) => Promise<string | null | undefined>;

export interface SubagentsSnapshot {
  agents: Subagent[];
  /** The machine's clock less this one's (ms): elapsed times count on its clock. */
  clockOffset: number;
}

export class SubagentsModel {
  private snap: SubagentsSnapshot = { agents: [], clockOffset: 0 };
  private listeners = new Set<() => void>();
  private path: string | null = null;
  private asking = false;
  private nextAsk = -Infinity;
  private expectingUntil = -Infinity;
  private starts = 0;
  private counted = { items: -1, last: '' as string | null };
  /** Date.now, for tests. */
  clock: () => number = () => Date.now();

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  get = () => this.snap;
  get agents() { return this.snap.agents; }
  private set(p: Partial<SubagentsSnapshot>) {
    this.snap = { ...this.snap, ...p };
    for (const l of [...this.listeners]) l();
  }

  /** Called with every poll of the chat; asks the machine only when due. */
  async poll(o: { agent: string | null | undefined; path: string | null | undefined; started: number; items: TranscriptItem[];
                  working: boolean; now?: number; exec: SubagentExec }): Promise<void> {
    const { agent, path, started, items, working, exec } = o;
    const now = o.now ?? this.clock();
    if (!agent || !SUBAGENT_AGENTS.has(agent) || !path) return;
    if (path !== this.path) {
      this.path = path;
      if (this.snap.agents.length) this.set({ agents: [] });
      this.nextAsk = -Infinity; this.expectingUntil = -Infinity; this.starts = 0; this.counted = { items: -1, last: '' };
    }
    const last = items.length ? items[items.length - 1].id : null;
    if (this.counted.items !== items.length || this.counted.last !== last) {
      this.counted = { items: items.length, last };
      let n = 0;
      for (const i of items) if (i.kind.t === 'toolUse' && startsSubagent(i.kind.name)) n++;
      if (n !== this.starts) {
        this.starts = n;
        this.nextAsk = -Infinity;
        // Its record can take a moment to appear.
        this.expectingUntil = now + 20_000;
      }
    }
    if (this.asking || now < this.nextAsk) return;
    this.asking = true;
    try {
      const began = this.clock();
      const answer = await this.ask(agent, path, started, exec);
      if (!answer || path !== this.path) { this.nextAsk = this.clock() + 15_000; return; }
      const after = this.clock();
      const agents = sameSubagents(answer.agents, this.snap.agents) ? this.snap.agents : answer.agents;
      const clockOffset = answer.now - after;
      if (agents !== this.snap.agents || clockOffset !== this.snap.clockOffset) this.set({ agents, clockOffset });
      const busy = agents.some(a => a.state === 'running') || after < this.expectingUntil;
      // A slow link is asked less often.
      const pause = busy ? Math.max(1500, (after - began) * 4)
        : working && agents.length ? 6000 : !agents.length && this.starts === 0 ? Infinity : 30_000;
      this.nextAsk = after + pause;
    } finally {
      this.asking = false;
    }
  }

  private async ask(agent: string, path: string, started: number, exec: SubagentExec) {
    const held = this.snap.agents;
    for (const script of [false, true]) {
      const cmd = subagentCommand(agent, path, started, held, script);
      if (!cmd) return null;
      let out: string | null | undefined;
      try { out = await exec(cmd, 20); } catch { return null; }
      if (out == null) return null;
      const r = parseSubagents(out, held);
      if (r.t === 'agents') return r;
      if (r.t === 'nothing') return null;
    }
    return null;
  }

  /** For shots. */
  show(list: Subagent[], clockOffset = 0) { this.set({ agents: list, clockOffset }); }
}

// ── Words (SubagentWords) ───────────────────────────────────────────────

export function subagentTint(s: SubagentState): string {
  switch (s) {
    case 'running': return '#3B82F6';
    case 'done': return '#30A46C';
    case 'failed': return '#E5484D';
    default: return '#8B8D98';
  }
}

export function stateName(s: SubagentState): string {
  switch (s) {
    case 'running': return 'Working';
    case 'done': return 'Done';
    case 'failed': return 'Failed';
    default: return 'Stopped';
  }
}

/** Every agent's names for the same few tools. */
export const stepCategory = (tool: string): Category => activityCategory(grokDisplayName(tool));

const lastPathComponent = (p: string) => {
  const s = p.replace(/\/+$/, '');
  const i = s.lastIndexOf('/');
  return s === '' ? p : i < 0 ? s : s.slice(i + 1);
};

function subject(s: SubagentStep): string {
  if (!s.detail) return humanTool(s.tool);
  switch (stepCategory(s.tool)) {
    case 'read': case 'edit': return s.detail.includes(' ') ? s.detail : lastPathComponent(s.detail);
    case 'other': case 'delegation': return humanTool(s.tool) + ' · ' + s.detail;
    default: return s.detail;
  }
}

export const did = (s: SubagentStep) => (s.worded ? s.detail : subject(s));

export function doing(s: SubagentStep): string {
  if (s.worded || !s.running) return did(s);
  const c = stepCategory(s.tool);
  return c === 'other' || c === 'delegation' ? subject(s) : categoryDoing(c, subject(s));
}

export const nowDoing = (a: Subagent) => (a.steps.length ? doing(a.steps[a.steps.length - 1]) : 'Starting…');

export function outcome(a: Subagent): string {
  const said = DecisionInboxModel.oneLine(a.state === 'failed' && a.error ? a.error : a.text);
  if ((a.state === 'failed' || a.state === 'done') && said) return said;
  return stateName(a.state);
}

/** Seconds as "41s", "1m 07s", "2h 05m". */
export function duration(t: number): string {
  const s = Math.trunc(Math.max(0, Math.min(t, 8_640_000)));
  if (s < 60) return `${s}s`;
  const two = (n: number) => String(n).padStart(2, '0');
  if (s < 3600) return `${Math.trunc(s / 60)}m ${two(s % 60)}s`;
  return `${Math.trunc(s / 3600)}h ${two(Math.trunc(s / 60) % 60)}m`;
}
