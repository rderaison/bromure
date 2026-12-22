// The messages waiting for a session's agent (ChatQueueStore.swift), kept
// apart from the chat's model: switching sessions drops the model, and a
// message still waiting has to be typed all the same. One at a time, once
// the agent has been idle a moment. In memory only: a reload loses them, but
// a second tab of this page can't type them too.

import type { TypeOutcome } from '../transcript/guestCommands';
import type { QueuedRow } from './queue';

const NOT_TYPED = 'Not sent — typing it into the session failed. Edit it or send it again.';
const NOT_DELIVERED = "Not delivered — it's in the agent's input box but its Return didn't take. Press Return in the terminal, or clear the box and send it again.";
const NOT_TAKEN = "Not delivered — the agent didn't take it. Edit it or send it again.";
const UNKNOWN = "The link dropped while sending this, so it may have arrived. Check the chat before you send it again.";
function refusalText(r: string) {
  switch (r) {
    case 'gone': return "Not sent — the session's tab is gone.";
    case 'identity': return 'Not sent — that tab is now another session’s.';
    case 'shell': return 'Not sent — the agent isn’t running in its tab.';
    default: return 'Not sent.';
  }
}

/** Why a message wasn't typed, for its row. Undefined for `held`: it waits. */
export function failureText(o: Exclude<TypeOutcome, 'typed'>): string | undefined {
  if (typeof o === 'object') return refusalText(o.refused);
  return o === 'held' ? undefined : o === 'unconfirmed' ? NOT_DELIVERED : o === 'dropped' ? NOT_TAKEN
    : o === 'unreachable' ? UNKNOWN : NOT_TYPED;
}

/** Held here, nothing wrong with it, nobody typing it. */
export const deliverable = (q: QueuedRow) => !!q.held && !q.failure && !q.sending;

/** The oldest deliverable one, and none while one is being typed. */
export const nextHeld = (rows: QueuedRow[]) => rows.some(q => q.held && q.sending) ? undefined : rows.find(deliverable);

/** The way to a session's agent (its live chat's model, on show or not). */
export interface HeldDriver {
  /** null: can't tell now (link down, no tab). */
  working(): boolean | null;
  type(text: string): Promise<TypeOutcome>;
  /** User turns read so far. */
  turns(): number;
}

const POLL_MS = 1000;
/** The status can blink idle between two requests of one turn. */
export const IDLE_BEFORE_DELIVERY_MS = 3000;

export class HeldQueue {
  rows: QueuedRow[] = [];
  /** Set while a held message is being typed. */
  delivering: Promise<void> | null = null;
  private driver: HeldDriver | null = null;
  private listeners = new Set<() => void>();
  private timer: ReturnType<typeof setTimeout> | null = null;
  private idleSince: number | null = null;

  subscribe(l: () => void) { this.listeners.add(l); return () => { this.listeners.delete(l); }; }
  setDriver(d: HeldDriver) { this.driver = d; this.arm(); }
  set(rows: QueuedRow[]) {
    this.rows = rows;
    for (const l of [...this.listeners]) l();
    this.arm();
  }
  update(id: string, f: (q: QueuedRow) => QueuedRow) { this.set(this.rows.map(q => q.id === id ? f(q) : q)); }

  private arm() {
    if (this.timer || this.delivering || !this.driver || !nextHeld(this.rows)) return;
    this.timer = setTimeout(() => { this.timer = null; this.tick(); }, POLL_MS);
  }

  private async tick() {
    const d = this.driver, next = nextHeld(this.rows);
    if (!d || !next) { this.idleSince = null; return; }
    if (d.working() !== false) this.idleSince = null;
    else if (this.idleSince == null) this.idleSince = Date.now();
    else if (Date.now() - this.idleSince >= IDLE_BEFORE_DELIVERY_MS) {
      // Whatever comes of it, the next try waits for a fresh idle stretch: a
      // dialog that just closed redraws, and text typed into that is lost.
      this.idleSince = null;
      this.delivering = this.deliver(d, next);
      await this.delivering;
      this.delivering = null;
    }
    this.arm();
  }

  /** Only `held` (nothing was typed) is tried again. Any other outcome stops
   *  on the row for the user to judge: never typed twice on a guess. */
  private async deliver(d: HeldDriver, q: QueuedRow) {
    const baseline = d.turns();
    this.update(q.id, x => ({ ...x, sending: true }));
    let o: TypeOutcome;
    try { o = await d.type(q.text); } catch { o = 'unreachable'; }
    this.update(q.id, x => o === 'typed'
      ? { ...x, sending: false, held: false, awaitingAnswer: undefined, handedOver: true, deliveredAt: Date.now(), baseline }
      : { ...x, sending: false, failure: failureText(o), awaitingAnswer: o === 'held' || undefined });
  }
}

const queues = new Map<string, HeldQueue>();
/** The session's queue. A host without an id (demo, tests) shares none. */
export function heldQueue(hostID: string | undefined, sessionID: string): HeldQueue {
  if (!hostID) return new HeldQueue();
  const key = hostID + ':' + sessionID;
  let q = queues.get(key);
  if (!q) queues.set(key, q = new HeldQueue());
  return q;
}
