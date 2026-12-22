// A server's agent update (POST /agent-update), followed from here. The
// server does the work: its workspaces, and the native machines attached to
// it. Mirrors AgentUpdateModel.swift / AgentUpdateView.swift.

import { AGENTS } from '../newsession/agents';

export interface UpdateAgent { tool: string; phase: 'waiting' | 'updating' | 'done' | 'failed'; before?: string; after?: string; why?: string }
/** How a machine stands before an update (a plan's rows). */
export type Power = 'on' | 'off' | 'suspended' | 'offline';
export interface UpdateRow {
  id: string; name: string; color?: string; phase: string; why?: string;
  agents: UpdateAgent[]; restarted: number; pending: number; manual?: number; power?: Power;
}
/** `plan`: what an update could cover ({action: plan}); nothing has started. */
export interface UpdateState { running: boolean; cancelled: boolean; rows: UpdateRow[]; plan?: boolean }

/** The server's answer, or null when it isn't one. */
export function parseUpdate(o: any): UpdateState | null {
  if (typeof o?.running !== 'boolean' || !Array.isArray(o.rows)) return null;
  return { running: o.running, cancelled: !!o.cancelled, ...(o.plan === true ? { plan: true } : {}),
           rows: o.rows.filter((r: any) => r?.id).map((r: any) => ({ ...r, agents: Array.isArray(r.agents) ? r.agents : [] })) };
}

// ── The choice before an update (AgentUpdatePick) ─────────────────────────

/** What the user left out the last time on a server: remembered per server. */
export interface Skipped { tools: string[]; workspaces: string[] }
const skippedKey = (server: string) => `agentUpdate.skipped.${server}`;
export function loadSkipped(server: string): Skipped {
  try {
    const o = JSON.parse(localStorage.getItem(skippedKey(server)) ?? '{}');
    const strings = (v: unknown) => Array.isArray(v) ? v.filter((x): x is string => typeof x === 'string') : [];
    return { tools: strings(o?.tools), workspaces: strings(o?.workspaces) };
  } catch { return { tools: [], workspaces: [] }; }
}
export function saveSkipped(server: string, s: Skipped) {
  try { localStorage.setItem(skippedKey(server), JSON.stringify({ tools: [...s.tools].sort(), workspaces: [...s.workspaces].sort() })); } catch { /* private mode */ }
}

const ORDER: string[] = AGENTS.map(a => a.id);
/** Every agent found in some row, in the app's order. */
export function pickTools(rows: UpdateRow[]): string[] {
  const found = new Set(rows.flatMap(r => r.agents.map(a => a.tool)));
  return [...ORDER.filter(t => found.has(t)), ...[...found].filter(t => !ORDER.includes(t)).sort()];
}
export const chosenTools = (rows: UpdateRow[], s: Skipped) => pickTools(rows).filter(t => !s.tools.includes(t));
/** Something to do there: connected, with one of the chosen agents. */
export const available = (r: UpdateRow, s: Skipped) => r.power !== 'offline' && r.agents.some(a => !s.tools.includes(a.tool));
export const isOn = (r: UpdateRow, s: Skipped) => available(r, s) && !s.workspaces.includes(r.id);
export const chosenRows = (rows: UpdateRow[], s: Skipped) => rows.filter(r => isOn(r, s)).map(r => r.id);
export const allOn = (rows: UpdateRow[], s: Skipped) => rows.filter(r => available(r, s)).every(r => isOn(r, s));
const flip = (list: string[], x: string) => list.includes(x) ? list.filter(y => y !== x) : [...list, x];
export const toggleTool = (s: Skipped, t: string): Skipped => ({ ...s, tools: flip(s.tools, t) });
export const toggleRow = (s: Skipped, id: string): Skipped => ({ ...s, workspaces: flip(s.workspaces, id) });
export function setAll(rows: UpdateRow[], s: Skipped, on: boolean): Skipped {
  const ids = rows.filter(r => available(r, s)).map(r => r.id);
  return { ...s, workspaces: on ? s.workspaces.filter(id => !ids.includes(id)) : [...new Set([...s.workspaces, ...ids])] };
}
/** A plan row's line under its name. */
export function powerNote(r: UpdateRow): string | null {
  switch (r.power) {
    case 'off': case 'suspended': return 'Started for the update, then put back';
    case 'offline': return 'Not connected';
    default: return null;
  }
}

export const rowFailed = (r: UpdateRow) => r.phase === 'failed' || r.agents.some(a => a.phase === 'failed');
export const rowOver = (r: UpdateRow) => ['finished', 'failed', 'skipped'].includes(r.phase);
/** Still worth asking about: installing, or agents to restart once idle. */
export const unsettled = (s: UpdateState | null) => !!s && (s.running || s.rows.some(r => r.pending > 0));

export function rowStatus(r: UpdateRow): string {
  switch (r.phase) {
    case 'starting': return 'Starting the workspace…';
    case 'updating': return 'Updating…';
    case 'skipped': return 'Skipped';
    case 'failed': return r.why || 'Failed';
    case 'restarting': case 'finished':
      if (r.pending > 0) return `Restarts when idle: ${r.pending}`;
      if ((r.manual ?? 0) > 0) return `Restart yourself: ${r.manual}`;
      return r.restarted > 0 ? `Restarted: ${r.restarted}` : 'Updated';
    default: return 'Waiting';
  }
}

export function agentStatus(a: UpdateAgent): string {
  switch (a.phase) {
    case 'updating': return 'Installing…';
    case 'done': return !a.before || a.before === a.after ? a.after ?? '' : `${a.before} → ${a.after}`;
    case 'failed': return a.why || 'Failed';
    default: return '';
  }
}

// ── What the sheet sends, and says ───────────────────────────────────────

/** Update: the ticked workspaces with the ticked agents; null when nothing would be. */
export function startBody(rows: UpdateRow[], s: Skipped): { action: 'start'; workspaces: string[]; tools: string[] } | null {
  const workspaces = chosenRows(rows, s);
  return workspaces.length ? { action: 'start', workspaces, tools: chosenTools(rows, s) } : null;
}

/** Try Again: the failed workspaces with the agents the update ran with (an
 *  update found under way was chosen elsewhere: its rows say with what), or a
 *  fresh plan when none failed. */
export function retryBody(failed: string[], tools: string[] | null, rows: UpdateRow[]): Record<string, unknown> {
  if (!failed.length) return { action: 'plan' };
  const known = tools ?? pickTools(rows);
  return { action: 'start', workspaces: failed, ...(known.length ? { tools: known } : {}) };
}

/** What to say when the server refused or didn't answer. A server from before
 *  the choice doesn't know "plan" (400); one from before updates from here
 *  doesn't know the route (404). */
export function failureNote(name: string, status: number | undefined, action: unknown, error: unknown, running: boolean): string {
  if (status === undefined) return running ? `${name} isn’t answering. Its update carries on.` : `${name} didn’t answer. Try again in a moment.`;
  if (status === 404 || (status === 400 && action === 'plan')) return `Update Bromure on ${name} first: it can’t update agents from here yet.`;
  return typeof error === 'string' && error ? error : `${name} didn’t answer. Try again in a moment.`;
}
