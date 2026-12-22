// A server's agent update (POST /agent-update), followed from here. The
// server does the work: its workspaces, and the native machines attached to
// it. Mirrors AgentUpdateModel.swift / AgentUpdateView.swift.

export interface UpdateAgent { tool: string; phase: 'waiting' | 'updating' | 'done' | 'failed'; before?: string; after?: string; why?: string }
export interface UpdateRow {
  id: string; name: string; color?: string; phase: string; why?: string;
  agents: UpdateAgent[]; restarted: number; pending: number; manual?: number;
}
export interface UpdateState { running: boolean; cancelled: boolean; rows: UpdateRow[] }

/** The server's answer, or null when it isn't one. */
export function parseUpdate(o: any): UpdateState | null {
  if (typeof o?.running !== 'boolean' || !Array.isArray(o.rows)) return null;
  return { running: o.running, cancelled: !!o.cancelled, rows: o.rows.filter((r: any) => r?.id).map((r: any) => ({ ...r, agents: Array.isArray(r.agents) ? r.agents : [] })) };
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
