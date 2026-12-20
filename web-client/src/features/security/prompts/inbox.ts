// The server's open questions (/state.pendingPrompts), as this client shows
// them: every one at once, whatever workspace it's about, until it's answered
// here or its id leaves /state (answered on another client or on the server,
// or withdrawn). No React in here, so the rules can be tested.

import type { RemoteHost } from '../../../core/remote/host';
import { seg } from '../../../core/remote/host';

export interface PromptCard {
  id: string;
  title: string;
  message: string;
  buttons: string[];
  /** The workspace it's about, when the server names one. */
  workspace?: string;
  /** Why the last answer from here didn't count. */
  error?: string;
}

type Host = Pick<RemoteHost, 'state' | 'target' | 'onState' | 'request' | 'refreshSoon'>;

/** A card that just appeared or moved ignores clicks this long: a prompt
 *  answered elsewhere leaves, the next one slides under the pointer, and the
 *  click meant for the first must not answer the second. */
export const SETTLE_MS = 500;

export class PromptInbox {
  /** The cards on show, oldest first. A new array whenever they change. */
  cards: readonly PromptCard[] = [];
  /** Live ids in the order this client first saw them: the server lists its
   *  prompts in no particular order, and it can differ between snapshots. */
  private order: string[] = [];
  /** Answered here: hidden until the id leaves /state. */
  private answered = new Set<string>();
  private errors = new Map<string, string>();
  private movedAt = new Map<string, number>();
  private listeners = new Set<() => void>();

  constructor(private host: Host, private now: () => number = () => performance.now()) {
    host.onState(() => this.update());
    this.update();
  }

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  get = () => this.cards;

  private update() {
    const state = this.host.state;
    const live = new Map<string, any>();
    for (const p of Array.isArray(state?.pendingPrompts) ? state.pendingPrompts : []) {
      if (typeof p?.id === 'string' && p.id) live.set(p.id, p);
    }
    this.order = [...this.order.filter(id => live.has(id)), ...[...live.keys()].filter(id => !this.order.includes(id))];
    for (const id of [...this.answered]) if (!live.has(id)) this.answered.delete(id);
    for (const id of [...this.errors.keys()]) if (!live.has(id)) this.errors.delete(id);

    const next = this.order.filter(id => !this.answered.has(id)).map((id): PromptCard => {
      const p = live.get(id);
      return {
        id,
        title: typeof p.title === 'string' && p.title ? p.title : `Bromure — ${this.host.target.name}`,
        message: typeof p.message === 'string' ? p.message : '',
        buttons: Array.isArray(p.buttons) && p.buttons.length ? p.buttons.map(String) : ['OK'],
        workspace: state?.workspaces?.find(w => w.id === p.profileID)?.name,
        error: this.errors.get(id),
      };
    });
    if (JSON.stringify(next) === JSON.stringify(this.cards)) return;

    // Everything from the first card that differs on down has moved.
    const same = (i: number) => JSON.stringify(next[i]) === JSON.stringify(this.cards[i]);
    let from = 0;
    while (from < next.length && same(from)) from++;
    const t = this.now();
    this.movedAt = new Map(next.map((c, i) => [c.id, i < from ? this.movedAt.get(c.id) ?? t : t]));
    this.cards = next;
    for (const l of [...this.listeners]) l();
  }

  /** Answer a prompt with the button at `choice`. The card goes at once; it
   *  comes back, saying so, when the answer didn't reach the server. */
  /** True once the server has it, or says it's gone; false when it
   *  wasn't sent or didn't arrive (the card is back to answer again).
   *  `fromCard`: a click on a card, held off while the cards just moved
   *  (another surface -- the inbox -- isn't under the pointer). */
  async answer(id: string, choice: number, fromCard = true): Promise<boolean> {
    const card = this.cards.find(c => c.id === id);
    if (!card || choice < 0 || choice >= card.buttons.length) return false;
    if (fromCard && this.now() - (this.movedAt.get(id) ?? 0) < SETTLE_MS) return false;
    this.answered.add(id);
    this.errors.delete(id);
    this.update();
    let ok = true;
    try {
      await this.host.request('POST', `/prompts/${seg(id)}/answer`, { choice });
    } catch (e: any) {
      // 404: another surface answered first (or it expired). Nothing to say;
      // the id is leaving /state.
      if (e?.status !== 404) {
        console.warn('prompt answer', e);
        ok = false;
        this.answered.delete(id);
        this.errors.set(id, 'Your answer didn\'t reach the server. Try again.');
        this.update();
      }
    }
    this.host.refreshSoon();
    return ok;
  }
}

const inboxes = new WeakMap<RemoteHost, PromptInbox>();
export function promptInbox(host: RemoteHost): PromptInbox {
  let inbox = inboxes.get(host);
  if (!inbox) { inbox = new PromptInbox(host); inboxes.set(host, inbox); }
  return inbox;
}
