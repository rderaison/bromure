// The queued-message strip's rules (QueuedMessage in SessionChatModels.swift,
// reconcileQueued / QueuedMessagesStrip in BeautifiedSessionView.swift):
// a message sent while the agent works goes into the agent's own queue
// (Claude, omp, Codex) and shows "Delivered — queued by <agent>" until its
// turn appears, or for 30 s at most.

import { DROP_DIR } from './model';

export interface QueuedRow {
  id: string;
  text: string;
  /** Waiting on Bromure (never typed, or a failure): not in the agent's queue. */
  held?: boolean;
  failure?: string;
  awaitingAnswer?: boolean;
  /** Being typed in right now. */
  sending?: boolean;
  /** Typed straight into the agent's own queue. */
  handedOver?: boolean;
  /** When the agent got it (ms). */
  deliveredAt?: number;
  /** User turns in the transcript when it was queued. */
  baseline?: number;
}

/** AgentQueueSupport.mode: into the agent's own queue at once, or held by Bromure. */
export const queuesNatively = (agent?: string) => agent === 'claude' || agent === 'omp' || agent === 'codex';

/** How long a delivered row stays on the strip at most. */
export const DELIVERED_SHOWN_MS = 30_000;

export const agentHasIt = (q: QueuedRow) => !q.held && q.handedOver === true;

export function deliveredExpired(q: QueuedRow, now: number): boolean {
  return agentHasIt(q) && q.deliveredAt != null && now - q.deliveredAt >= DELIVERED_SHOWN_MS;
}

/** The rows on show: a delivered one leaves after DELIVERED_SHOWN_MS. */
export const shownQueued = (rows: QueuedRow[], now: number) => rows.filter(q => !deliveredExpired(q, now));

/** Edit is never offered once the agent has it (it would go twice). */
export function offersEdit(q: QueuedRow, alwaysEditable = false): boolean {
  if (q.sending) return false;
  if (q.failure) return true;
  if (agentHasIt(q)) return false;
  return !!q.held || alwaysEditable;
}
export const offersDelete = (q: QueuedRow, alwaysEditable = false) => (!!q.held || !!q.failure || alwaysEditable) && !q.sending;

export function queuedIcon(q: QueuedRow): string {
  return q.failure ? 'exclamationmark.triangle'
    : q.awaitingAnswer ? 'hand.raised'
    : agentHasIt(q) ? 'checkmark.circle'
    : q.held ? 'clock' : 'text.line.last.and.arrowtriangle.forward';
}

export function queuedStatus(q: QueuedRow, agent: string): { text: string; tone: 'red' | 'orange' | 'secondary' } {
  if (q.failure) return { text: q.failure, tone: 'red' };
  if (q.awaitingAnswer) return { text: agent ? `Waiting — ${agent} is asking you something; answer the card first`
    : 'Waiting — the agent is asking you something; answer the card first', tone: 'orange' };
  if (agentHasIt(q)) return { text: agent ? `Delivered — queued by ${agent}` : 'Delivered — queued by the agent', tone: 'secondary' };
  if (q.held) return { text: agent ? `Queued — sent when ${agent} is done` : 'Queued — sent when the agent is done', tone: 'secondary' };
  return { text: agent ? `Queued — ${agent} reads it next` : 'Queued — the agent reads it next', tone: 'secondary' };
}

const isDrop = (w: string) => w.startsWith(DROP_DIR + '/') || w.startsWith('~/.bromure/drops/');

/** The words of a message, without attachment paths or "[Image #n]" placeholders. */
export function withoutAttachments(s: string): string {
  return s.replace(/\[Image #\d+\]/g, ' ').split(/\s+/).filter(w => w && !isDrop(w)).join(' ');
}
export const isFileOnly = (typed: string) => typed.includes(DROP_DIR) && withoutAttachments(typed) === '';

/** A recorded turn that is a message Bromure typed, altered on the way in. */
export function typedBecame(typed: string, turn: string): boolean {
  const a = [...typed.split(/\s+/).filter(Boolean).join(' ')];
  const b = [...turn.split(/\s+/).filter(Boolean).join(' ')];
  if (a.length < 16 || !b.length) return false;
  let n = 0;
  while (n < Math.min(a.length, b.length) && a[n] === b[n]) n++;
  return n >= 16 && n >= a.length * 0.6;
}

/** The rows the agent has (typed into its queue) that the transcript shows
 *  as a turn by now (words, a message sent with files, files only), each turn
 *  resolving one row. A row still being sent is never matched (Finding
 *  CWE-362): its text isn't final (empty while files of a files-only message
 *  are staged, and `t.includes('')` matches any turn), so a previous turn
 *  recorded late would take it off the strip, and its refusal or timeout,
 *  arriving after, would have no row left to show on, nor a Retry. */
export function resolvedQueued(rows: QueuedRow[], turns: string[]): Set<string> {
  const gone = new Set<string>();
  const taken = new Set<number>();
  const paths = (s: string) => s.split(/\s+/).filter(w => w.startsWith(DROP_DIR));
  for (const q of rows) {
    if (!agentHasIt(q)) continue;
    const base = q.baseline ?? 0;
    let hit = -1;
    if (isFileOnly(q.text)) {
      const mine = paths(q.text);
      hit = turns.findIndex((t, i) => i >= base && !taken.has(i) && paths(t).some(p => mine.includes(p)));
      if (hit < 0) hit = turns.findIndex((t, i) => i >= base && !taken.has(i) && withoutAttachments(t) === '');
    } else {
      const words = withoutAttachments(q.text);
      hit = turns.findIndex((t, i) => i >= base && !taken.has(i) && (t.includes(q.text) || (!!words && q.text.includes(DROP_DIR) && withoutAttachments(t).includes(words))));
      if (hit < 0) hit = turns.findIndex((t, i) => i >= base && !taken.has(i) && typedBecame(q.text, t));
    }
    if (hit >= 0) { taken.add(hit); gone.add(q.id); }
  }
  return gone;
}
