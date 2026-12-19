// The Findings table's ticks and bulk bar, apart from the views
// (AutomationHubView.swift FindingBulk, FindingsList.range,
// HubFindingsTab.selectionAfterChange). Pure, and tested.

const OPEN = ['new', 'triaged', 'inProgress', 'inReview'];
const isOpen = (s: string) => OPEN.includes(s);

interface F { id: string; status: string; taskID?: string | null; screenWarning?: string | null }

/** The ones an agent can still be given: open, no fix of their own yet. */
export const handable = <T extends F>(fs: T[]): T[] => fs.filter(f => isOpen(f.status) && !f.taskID);

/** The triage verbs that apply to the ticked findings. */
export function triage(fs: F[]) {
  return {
    backlog: fs.filter(f => f.status === 'new').map(f => f.id),
    close: fs.filter(f => isOpen(f.status)).map(f => f.id),
    reopen: fs.filter(f => !isOpen(f.status)).map(f => f.id),
  };
}

/** A hand-over's answer. */
export type HandOverReply = { kind: 'done' } | { kind: 'flagged'; warning?: string } | { kind: 'failed'; why: string };

export const FLAGGED_WHY = 'a flagged finding needs your OK — send it on its own';

/** The replies of a batch, counted until all are in. */
export class Tally {
  sent = 0; replies = 0; firstFailure: string | null = null;
  constructor(readonly total: number) {}
  get finished() { return this.replies >= this.total; }
  add(r: HandOverReply) {
    this.replies++;
    if (r.kind === 'done') this.sent++;
    else if (r.kind === 'flagged') this.firstFailure ??= FLAGGED_WHY;
    else this.firstFailure ??= r.why;
  }
}

export const partialText = (sent: number, total: number, why: string) => `${sent} of ${total} went; the others didn't: ${why}`;

/** The rows from `a` to `b` (either order), both included; just `b` when `a` isn't shown. */
export function range(a: string, b: string, rows: string[]): string[] {
  const i = rows.indexOf(a), j = rows.indexOf(b);
  if (i < 0 || j < 0) return [b];
  return rows.slice(Math.min(i, j), Math.max(i, j) + 1);
}

/** The selection once the rows changed: a finding that left them is no
 *  longer selected; one not among the rows yet (a jump ahead of the
 *  mirror) stays. */
export function selectionAfterChange(selected: string | null, old: string[], now: string[]): string | null {
  if (!selected || !old.includes(selected) || now.includes(selected)) return selected;
  return null;
}

/** Ticks only on rows the filters show. */
export const ticksShown = (ticked: Set<string>, rows: string[]) => new Set(rows.filter(id => ticked.has(id)));

/** The header's tick-all glyph: none / some / every row shown. */
export function tickAllState(ticked: Set<string>, rows: string[]): 'none' | 'some' | 'all' {
  if (rows.length && rows.every(id => ticked.has(id))) return 'all';
  return ticked.size ? 'some' : 'none';
}

/** Which of `ids` go, once the user chose about the flagged ones. */
export function gate(ids: string[], flagged: Set<string>, includeFlagged: boolean) {
  return { send: includeFlagged ? ids : ids.filter(id => !flagged.has(id)), confirmed: includeFlagged ? flagged : new Set<string>() };
}
