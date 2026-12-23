// The decisions inbox — a port of DecisionInbox.swift (DecisionInboxModel).
// Every moment an agent waits on the user is one ranked message, read and
// answered like mail. Nothing here owns state the host didn't already have:
// decisions are derived from the mirrored sessions, tasks and pending
// prompts on every refresh. What the inbox adds is the question's detail
// (read on demand from the transcript and the screen), what the user put
// away ("Done"), and the ranking. Keep it in step with the Swift.

import { displayRequest, type DisplayRequest } from '../stage/chat/rows';
import type { AgentSession } from '../../core/remote/types';
import type { CodingTask } from '../boards/model';
import type { TranscriptItem, TranscriptQuestion } from '../stage/transcript/types';
import { questionResolved } from '../stage/transcript/types';
import { confirmKey, overLimit, textKey } from '../stage/transcript/guestCommands';
import { classify, failureStands, keysPicking, normalize, type TerminalPrompt, type SessionFailure, liveMenu, matches } from './screen';
import { screenShowsBusy } from '../stage/chat/interrupt';
import { groupRows, rowID, type DecisionGroup, type GroupAction, type InboxBatch, type InboxRow } from './groups';

export type DecisionKind = 'question' | 'approval' | 'signIn' | 'failure' | 'turnDone' | 'taskAsk' | 'consent';

export const KIND_LABEL: Record<DecisionKind, string> = {
  question: 'Asks you', approval: 'Approval', signIn: 'Sign in', failure: 'Blocked',
  turnDone: 'Finished', taskAsk: 'Task question', consent: 'Security',
};
export const KIND_SYMBOL: Record<DecisionKind, string> = {
  question: 'questionmark.bubble', approval: 'hand.raised', signIn: 'person.badge.key',
  failure: 'exclamationmark.octagon', turnDone: 'checkmark.seal', taskAsk: 'checklist', consent: 'lock.shield',
};

export type Priority = 1 | 2 | 3 | 4;   // low, normal, high, urgent
export const PRIORITY_LABEL: Record<Priority, string> = { 1: 'Low', 2: 'Normal', 3: 'High', 4: 'Urgent' };

/** One thing waiting on the user. */
export interface Decision {
  /** "s:<session>", "t:<task>", "c:<consent request>". */
  id: string;
  kind: DecisionKind;
  priority: Priority;
  subject: string;
  preview: string;
  /** Who's asking (undefined: Bromure itself). */
  tool?: string;
  nickname?: string;
  workspace: string;
  /** ms since epoch. */
  at: number;
  unread: boolean;
  sessionID?: string;
  taskID?: string;
  askID?: string;
  consentID?: string;
  choices: string[];
  denyIndex?: number;
  deadline?: number;
  signature: string;
  readKey: string;
  /** Why it failed, when trying again may be all it takes. */
  cause?: 'limit' | 'unreachable';
}

export const isAsk = (d: Decision) => d.kind !== 'turnDone';

/** "@nick" when the session has one, else its agent. */
export function sender(d: Decision, toolName: (t: string) => string): string {
  if (d.nickname) return '@' + d.nickname;
  if (d.tool) return toolName(d.tool);
  return d.kind === 'taskAsk' ? 'Task board' : 'Bromure';
}

/** What a decision says, read when it's opened (or ahead of time). */
export interface DecisionDetail {
  earlier: TranscriptItem[];
  message?: string;
  messageAt?: number;
  /** The charts it drew in that turn (`show_chart`), oldest first. */
  charts: DisplayRequest[];
  questions: TranscriptQuestion[];
  askedAt?: number;
  answeredHost: boolean;
  prompt?: TerminalPrompt;
  failure?: SessionFailure;
  /** Its screen was to be read and couldn't be (nothing known from before):
   *  what it asks isn't known yet, and it's read again in a while. */
  screenMissed?: boolean;
  signature: string;
  readAt: number;
}

/** FNV-1a 64 over the question texts and labels, or the dialog's — base 36. */
export function fingerprint(d: DecisionDetail): string {
  const parts: string[] = [];
  for (const q of d.questions) { parts.push(q.question); parts.push(...q.options.map(o => o.label)); }
  if (d.prompt) {
    const p = d.prompt;
    parts.push(swiftKind(p.kind), p.title, p.detail, ...p.options.map(o => o.label));
  }
  if (!parts.length) return '';
  let h = 0xcbf29ce484222325n;
  const mask = (1n << 64n) - 1n;
  for (const b of new TextEncoder().encode(parts.join('\u001f'))) h = ((h ^ BigInt(b)) * 0x100000001b3n) & mask;
  return h.toString(36);
}
/** Swift's "\(p.kind)" for TerminalPrompt.Kind. */
const swiftKind = (k: string) => k;

export interface DecisionConsent {
  id: string; profileID?: string; title: string; message: string; choices: string[];
  denyIndex?: number; deadline?: number; askedAt: number;
}

export type SessionBucket = 'needsYou' | 'working' | 'idle' | 'asleep' | 'ended';

/** What the inbox needs from the window: the records, and ways to answer. */
export interface DecisionInboxHost {
  sessions(): AgentSession[];
  bucket(s: AgentSession): SessionBucket;
  workspaceName(profileID: string): string;
  tasks(): CodingTask[];
  consents(): DecisionConsent[];
  lastReply(id: string): string | undefined;
  transcript(s: AgentSession): Promise<TranscriptItem[]>;
  screen(s: AgentSession): Promise<string | null>;
  send(s: AgentSession, text: string): Promise<void>;
  pressKeys(s: AgentSession, keys: string[]): Promise<void>;
  answerQuestions(s: AgentSession, keys: string[]): Promise<void>;
  markRead(id: string): void;
  answerTask(taskID: string, askID: string | undefined, text: string): Promise<boolean>;
  answerConsent(id: string, choice: number): boolean;
  openChat(sessionID: string): void;
  openTask(taskID: string): void;
}

/** Where the inbox keeps what the user put away and what they read. */
export interface InboxStore { get(key: string): Record<string, string>; set(key: string, v: Record<string, string>): void }

export const memoryStore = (): InboxStore => {
  const m = new Map<string, Record<string, string>>();
  return { get: k => ({ ...(m.get(k) ?? {}) }), set: (k, v) => { m.set(k, { ...v }); } };
};

export class InboxError extends Error {}

export type Tab = 'needsYou' | 'inProgress' | 'done';
export const TAB_TITLE: Record<Tab, string> = { needsYou: 'For you', inProgress: 'In progress', done: 'Done' };

const DELEGATION_PREFIX = '[Delegation notice]';
const SWITCHBOARD_PREFIX = '[Switchboard]';
const POLICY_PREFIX = '[Bromure policy]';

const isSwitchboard = (s: AgentSession) => s.role === 'switchboard';
const has = (d: unknown) => typeof d === 'string' && d.length > 0;
const ms = (d: unknown) => (typeof d === 'string' && d ? Date.parse(d) : NaN);
const sessionAt = (s: AgentSession) => { const a = ms(s.activeAt); return Number.isFinite(a) ? a : (ms(s.createdAt) || 0); };
const isUnread = (s: AgentSession) => ((s.replies as number) ?? 0) > ((s.readReplies as number) ?? 0);

export interface InboxSnapshot {
  tab: Tab; toolFilter?: string; openID?: string; focusID?: string;
  needsYou: Decision[]; inProgress: Decision[]; done: Decision[];
  details: Record<string, DecisionDetail>; loading: ReadonlySet<string>; sending: ReadonlySet<string>;
  errors: Record<string, string>;
  grouping: boolean; expanded: ReadonlySet<string>; skipped: ReadonlySet<string>;
  groupReply?: { id: string; text: string }; batch?: InboxBatch;
}

export class DecisionInboxModel {
  static readonly freshWindow = 24 * 3600_000;
  static readonly doneWindow = 7 * 24 * 3600_000;
  static readonly rereadAfter = 15_000;
  static readonly retryAfter = 4_000;
  /** The read key in a session decision's signature, "kind:replies:error:count:fingerprint". */
  static signatureKey(sig: string): string | undefined {
    const parts = sig.split(':');
    return parts.length === 5 ? parts.slice(1, 4).join(':') : undefined;
  }
  static readonly unreadMark = '~';
  static readonly dismissedKey = 'decisionInbox.dismissed';
  static readonly seenKey = 'decisionInbox.seen';
  static readonly groupingKey = 'decisionInbox.grouping';

  tab: Tab = 'needsYou';
  toolFilter?: string;
  openID?: string;
  focusID?: string;
  needsYou: Decision[] = [];
  inProgress: Decision[] = [];
  done: Decision[] = [];
  details: Record<string, DecisionDetail> = {};
  /** Conversations that couldn't be read, for which read key, and when to try
   *  again: after 4 s, then twice as long each time, up to a minute. */
  private missed = new Map<string, { key: string; tries: number; until: number }>();
  loading = new Set<string>();
  sending = new Set<string>();
  errors: Record<string, string> = {};
  /** Messages one answer settles fold into one row (groups.ts). */
  grouping: boolean;
  /** The groups open in the list. */
  expanded = new Set<string>();
  /** Members left out of their group's answer. */
  skipped = new Set<string>();
  /** The group a reply to all is being written for, and the reply. */
  groupReply?: { id: string; text: string };
  /** The last answer given to a group: held for its Undo, then going out. */
  batch?: InboxBatch;
  /** How long an answer to a group can be undone (ms). */
  undoWindow = 6000;
  private batchTimer: ReturnType<typeof setTimeout> | null = null;
  private batchSeq = 0;
  /** The messages answers are held or on their way for, as they stand now
   *  (null: gone from the records): out of the list, and back in it if the
   *  answer didn't go. */
  private held = new Map<string, Decision | null>();

  private dismissed: Record<string, string>;
  private seen: Record<string, string>;
  private resolved: { decision: Decision; at: number }[] = [];
  private heldUnread: Record<string, Decision> = {};
  /** Put away, read, still waiting on the user: read again like what's on
   *  show (prefetch) -- the next ask in the same turn changes no reply
   *  count, only a new reading tells it from the one put away. */
  private putAway: Record<string, Decision> = {};
  private timer: ReturnType<typeof setInterval> | null = null;
  private prefetching = false;
  private listeners = new Set<() => void>();
  private snap: InboxSnapshot;

  constructor(public host: DecisionInboxHost | null, private store: InboxStore = memoryStore(), private clock: () => number = Date.now) {
    this.dismissed = store.get(DecisionInboxModel.dismissedKey);
    this.seen = store.get(DecisionInboxModel.seenKey);
    this.grouping = store.get(DecisionInboxModel.groupingKey).on !== '0';
    this.snap = this.makeSnap();
  }

  // ── observation ──
  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  getSnapshot = () => this.snap;
  private makeSnap(): InboxSnapshot {
    return {
      tab: this.tab, toolFilter: this.toolFilter, openID: this.openID, focusID: this.focusID,
      needsYou: this.needsYou, inProgress: this.inProgress, done: this.done, details: this.details,
      loading: new Set(this.loading), sending: new Set(this.sending), errors: { ...this.errors },
      grouping: this.grouping, expanded: new Set(this.expanded), skipped: new Set(this.skipped),
      groupReply: this.groupReply, batch: this.batch && { ...this.batch },
    };
  }
  /** Publish a change (a new snapshot, so React sees it). */
  changed() { this.snap = this.makeSnap(); for (const l of [...this.listeners]) l(); }

  setTab(t: Tab) { this.tab = t; this.openID = undefined; this.reconcileFocus(); this.changed(); }
  setToolFilter(t?: string) { this.toolFilter = t; this.reconcileFocus(); this.changed(); }
  setFocus(id?: string) { this.focusID = id; this.changed(); }

  // ── lists ──
  private listFor(t: Tab) { return t === 'needsYou' ? this.needsYou : t === 'inProgress' ? this.inProgress : this.done; }
  get visibleList(): Decision[] {
    const l = this.listFor(this.tab);
    return this.toolFilter ? l.filter(d => d.tool === this.toolFilter) : l;
  }
  /** The agents in the current tab with how many each has, in the tools' order. */
  toolCounts(order: string[]): { tool: string; count: number }[] {
    const counts = new Map<string, number>();
    for (const d of this.listFor(this.tab)) if (d.tool) counts.set(d.tool, (counts.get(d.tool) ?? 0) + 1);
    return order.filter(t => counts.has(t)).map(t => ({ tool: t, count: counts.get(t)! }));
  }
  /** The list as it's drawn: what takes the same answer in one row. */
  get rows(): InboxRow[] {
    if (!this.grouping || this.tab !== 'needsYou') return this.visibleList.map(d => ({ t: 'one', d }));
    return groupRows(this.visibleList, this.details, DecisionInboxModel.oneLine);
  }
  /** What the keyboard steps through: the rows, and an open group's own. */
  private rowIDs(rows: InboxRow[]): string[] {
    return rows.flatMap(r => r.t === 'group' && this.expanded.has(r.g.id) ? [r.g.id, ...r.g.members.map(d => d.id)] : [rowID(r)]);
  }
  /** The messages in the order the list shows them. */
  private get ordered(): Decision[] {
    return this.rows.flatMap(r => r.t === 'one' ? [r.d] : r.g.members);
  }
  group(id: string): DecisionGroup | undefined {
    for (const r of this.rows) if (r.t === 'group' && r.g.id === id) return r.g;
    return undefined;
  }
  toggleGroup(id: string) {
    if (!this.expanded.delete(id)) this.expanded.add(id);
    this.focusID = id;
    this.changed();
  }
  setGrouping(on: boolean) {
    this.grouping = on;
    this.store.set(DecisionInboxModel.groupingKey, { on: on ? '1' : '0' });
    this.reconcileFocus();
    this.changed();
  }
  /** Leave a member out of its group's answer, or take it back in. */
  toggleSkipped(id: string) {
    if (!this.skipped.delete(id)) this.skipped.add(id);
    this.changed();
  }
  setGroupReply(r?: { id: string; text: string }) { this.groupReply = r; this.changed(); }

  get unreadCount() { return this.needsYou.filter(d => d.unread).length; }
  /** What waits on the user (the badge); finished turns aside. */
  get askCount() { return this.needsYou.filter(isAsk).length; }
  get freshCount() { return this.needsYou.length - this.askCount; }

  decision(id: string): Decision | undefined {
    return this.needsYou.find(d => d.id === id) ?? this.inProgress.find(d => d.id === id)
      ?? this.done.find(d => d.id === id) ?? this.heldUnread[id] ?? this.held.get(id) ?? undefined;
  }

  start() {
    this.refresh();
    if (this.timer) clearInterval(this.timer);
    this.timer = setInterval(() => this.refresh(), 1000);
  }
  /** Thrown away: an answer still held for its Undo goes nowhere (the Mac
   *  cancels its batch task with the model). */
  stop() { if (this.timer) clearInterval(this.timer); this.timer = null; this.cancelBatchTimer(); }

  private persist() {
    this.store.set(DecisionInboxModel.dismissedKey, this.dismissed);
    this.store.set(DecisionInboxModel.seenKey, this.seen);
  }

  /** Rebuild the lists from the records. */
  refresh(now = this.clock()) {
    const host = this.host;
    if (!host) return;
    let needs: Decision[] = [];
    let working: Decision[] = [];
    let finished: Decision[] = [];
    const tasks = host.tasks();
    const tasksBySession = new Map<string, CodingTask>();
    for (const t of tasks) if (t.stage !== 'done' && t.sessionID && !tasksBySession.has(t.sessionID)) tasksBySession.set(t.sessionID, t);
    const sessions = host.sessions();
    for (const s of sessions) {
      if (has(s.deletedAt) || has(s.archivedAt) || isSwitchboard(s)) continue;
      const bucket = host.bucket(s);
      const ws = host.workspaceName(s.profileID);
      const task = tasksBySession.get(s.id);
      if (task && task.pendingQuestion != null) continue;
      switch (bucket) {
        case 'needsYou':
          needs.push(this.sessionDecision(s, ws));
          break;
        case 'working':
          working.push(base({
            id: 's:' + s.id, kind: 'turnDone', priority: 1, subject: s.title,
            preview: host.lastReply(s.id) ?? 'Working…', tool: s.tool, workspace: ws, at: sessionAt(s),
            unread: false, sessionID: s.id, signature: 'working',
          }));
          break;
        case 'idle': case 'asleep': {
          const d = this.turnDecision(s, ws);
          const age = now - d.at;
          const unread = isUnread(s) && this.dismissed[d.id] !== d.signature;
          if (unread && age < DecisionInboxModel.freshWindow
            && !DecisionInboxModel.turnForSomeoneElse(s, task, this.details[d.id], d.readKey)) {
            needs.push(d);
          } else if (age < DecisionInboxModel.doneWindow) {
            finished.push({ ...d, unread: unread && d.unread });
          }
          break;
        }
        case 'ended': break;
      }
    }
    for (const t of tasks) {
      const q = t.pendingQuestion;
      if (!q) continue;
      const sid = 't:' + t.id;
      const sig = 'ask:' + (t.pendingAskID ?? q);
      const upd = ms(t.updatedAt);
      needs.push(base({
        id: sid, kind: 'taskAsk', priority: 3, subject: t.title, preview: DecisionInboxModel.oneLine(q),
        tool: t.sessionID ? sessions.find(s => s.id === t.sessionID)?.tool : undefined,
        workspace: host.workspaceName(t.profileID), at: Number.isFinite(upd) ? upd : now,
        unread: this.seen[sid] !== sig, sessionID: t.sessionID, taskID: t.id, askID: t.pendingAskID, signature: sig,
      }));
    }
    for (const c of host.consents()) {
      const id = 'c:' + c.id;
      needs.push(base({
        id, kind: 'consent', priority: 4, subject: c.title, preview: DecisionInboxModel.oneLine(c.message),
        workspace: c.profileID ? host.workspaceName(c.profileID) : '', at: c.askedAt,
        unread: this.seen[id] !== 'c', consentID: c.id, choices: c.choices, denyIndex: c.denyIndex,
        deadline: c.deadline, signature: 'c',
      }));
    }
    // Put away before it was read: the first reading says what was put away
    // — unless what it reads was asked after (that's new).
    for (const d of needs) {
      const mark = this.dismissed[d.id];
      const read = this.details[d.id];
      if (!mark || !mark.startsWith(DecisionInboxModel.unreadMark + d.readKey + '@') || !read || read.signature !== d.readKey || read.screenMissed) continue;
      const atS = parseFloat(mark.split('@').pop() ?? '');
      const at = Number.isFinite(atS) ? atS * 1000 : undefined;
      if (read.askedAt !== undefined && at !== undefined && read.askedAt > at) delete this.dismissed[d.id];
      else this.dismissed[d.id] = d.signature;
      this.persist();
    }
    this.heldUnread = {};
    this.putAway = {};
    needs = needs.filter(d => {
      const mark = this.dismissed[d.id];
      if (!mark) return true;
      if (mark.startsWith(DecisionInboxModel.unreadMark + d.readKey + '@')) {
        this.heldUnread[d.id] = d;
        const read = this.details[d.id];
        const stale = !read || read.signature !== d.readKey || (read.screenMissed && now - read.readAt > DecisionInboxModel.rereadAfter);
        if (stale && !this.loading.has(d.id)) this.later(d.id);
        return false;
      }
      // A screen that couldn't be read (a relaunch: nothing kept) can't tell
      // the dialog put away from none: held for this read key, and read
      // again with the rest put away.
      const read = this.details[d.id];
      const blind = !!read?.screenMissed && read.signature === d.readKey && DecisionInboxModel.signatureKey(mark) === d.readKey;
      if (mark !== d.signature && !blind) return true;
      if (d.sessionID && d.kind !== 'turnDone' && d.kind !== 'taskAsk') this.putAway[d.id] = d;
      return false;
    });
    if (this.held.size) {
      // Gone from the records meanwhile: nothing left to answer.
      const now = new Map(needs.map(d => [d.id, d] as const));
      for (const id of [...this.held.keys()]) this.held.set(id, now.get(id) ?? null);
      needs = needs.filter(d => !this.held.has(d.id));
    }
    needs.sort(DecisionInboxModel.rankedCmp);
    working.sort((a, b) => b.at - a.at);
    const liveIDs = new Set(needs.map(d => d.id));
    this.resolved = this.resolved.filter(r => !liveIDs.has(r.decision.id) && now - r.at <= DecisionInboxModel.doneWindow);
    const resolvedIDs = new Set(this.resolved.map(r => r.decision.id));
    finished = finished.filter(d => !resolvedIDs.has(d.id));
    finished.sort((a, b) => b.at - a.at);
    finished = [...this.resolved.map(r => ({ ...r.decision, at: r.at, unread: false })), ...finished];
    const nicks = new Map<string, string>();
    for (const s of sessions) if (s.nickname && !nicks.has(s.id)) nicks.set(s.id, s.nickname);
    const named = (l: Decision[]) => l.map(d => ({ ...d, nickname: d.sessionID ? nicks.get(d.sessionID) : undefined }));
    needs = named(needs); working = named(working); finished = named(finished);
    let dirty = false;
    if (!same(needs, this.needsYou)) { this.needsYou = needs; dirty = true; }
    if (!same(working, this.inProgress)) { this.inProgress = working; dirty = true; }
    if (!same(finished, this.done)) { this.done = finished; dirty = true; }
    if (this.openID && !this.decision(this.openID)) { this.openID = undefined; dirty = true; }
    if (this.reconcileFocus()) dirty = true;
    if (dirty) this.changed();
    this.prefetch();
  }

  private reconcileFocus(): boolean {
    const before = this.focusID;
    const shown = this.rows;
    const ids = this.rowIDs(shown);
    if (!this.focusID || !ids.includes(this.focusID)) {
      // Folded into a group since: the group's row.
      const f = this.focusID;
      const g = shown.find(r => r.t === 'group' && r.g.members.some(d => d.id === f));
      this.focusID = g ? rowID(g) : ids[0];
    }
    const waiting = new Set(this.needsYou.map(d => d.id));
    for (const id of [...this.skipped]) if (!waiting.has(id)) this.skipped.delete(id);
    return before !== this.focusID;
  }

  static turnForSomeoneElse(s: AgentSession, task: CodingTask | undefined, read: DecisionDetail | undefined, key: string): boolean {
    if (task || has(s.delegationID)) return true;
    if (!read || read.signature !== key) return false;
    return read.answeredHost;
  }

  static isHostLine(text: string): boolean {
    const t = text.trim();
    return [DELEGATION_PREFIX, SWITCHBOARD_PREFIX, POLICY_PREFIX].some(p => t.startsWith(p));
  }

  /** What blocks an agent first; then by priority; newest first. */
  static rankedCmp(a: Decision, b: Decision): number {
    if (isAsk(a) !== isAsk(b)) return isAsk(a) ? -1 : 1;
    if (a.priority !== b.priority) return b.priority - a.priority;
    return b.at - a.at;
  }

  private sessionDecision(s: AgentSession, workspace: string): Decision {
    const baseID = 's:' + s.id;
    let kind: DecisionKind;
    let priority: Priority;
    let preview: string;
    let cause: Decision['cause'];
    const pe = s.providerError as string | undefined;
    const le = s.lastError as string | undefined;
    if (s.needsSignIn === true || pe === 'auth') {
      kind = 'signIn'; priority = 3;
      preview = 'Its sign-in expired. Sign in again to let it carry on.';
    } else if (le) {
      kind = 'failure'; priority = 3;
      preview = DecisionInboxModel.oneLine(le);
    } else if (pe) {
      kind = 'failure'; priority = 3;
      cause = pe === 'quota' ? 'limit' : pe === 'blocked' ? undefined : 'unreachable';
      preview = pe === 'quota' ? 'It reached its usage limit.'
        : pe === 'blocked' ? 'Bromure blocked one of its requests.'
        : "Its model provider can't be reached.";
    } else {
      const d = this.details[baseID];
      if (d && d.questions.length) {
        kind = 'question';
        preview = DecisionInboxModel.oneLine(d.questions[0].question);
      } else if (d?.prompt) {
        kind = 'approval';
        const p = d.prompt;
        preview = DecisionInboxModel.oneLine(p.detail ? p.detail : promptHeadlineOf(p));
      } else {
        kind = 'question';
        const m = d?.message ?? this.host?.lastReply(s.id);
        preview = m != null ? DecisionInboxModel.oneLine(m) : 'Waiting for your answer.';
      }
      priority = 3;
    }
    const key = `${(s.replies as number) ?? 0}:${pe ?? ''}:${swiftCount(le)}`;
    const read = this.details[baseID]?.signature === key ? this.details[baseID] : undefined;
    const sig = `${kind}:${key}:${read ? fingerprint(read) : ''}`;
    return base({
      id: baseID, kind, priority, subject: s.title, preview, tool: s.tool, workspace, at: sessionAt(s),
      unread: this.seen[baseID] !== sig && (isUnread(s) || this.seen[baseID] === undefined),
      sessionID: s.id, signature: sig, readKey: key, ...(cause ? { cause } : {}),
    });
  }

  private turnDecision(s: AgentSession, workspace: string): Decision {
    const id = 's:' + s.id;
    const sig = `turn:${(s.replies as number) ?? 0}`;
    const m = this.details[id]?.message ?? this.host?.lastReply(s.id);
    return base({
      id, kind: 'turnDone', priority: 2, subject: s.title,
      preview: m != null ? DecisionInboxModel.oneLine(m) : "Finished. What's next?",
      tool: s.tool, workspace, at: sessionAt(s), unread: this.seen[id] !== sig, sessionID: s.id,
      signature: sig, readKey: sig,
    });
  }

  static oneLine(s: string): string {
    // A fence's insides (code, a diagram's source) aren't words, unless
    // there's nothing else.
    const outside: string[] = [], inside: string[] = [];
    let fenced = false;
    for (const line of s.split(/\r\n|[\r\n\u0085\u000b\u000c\u2028\u2029]/)) {
      if (/^[ \t]*(```|~~~)/.test(line)) fenced = !fenced;
      else if (line) (fenced ? inside : outside).push(line);
    }
    const flat = (outside.length ? outside : inside).map(line => {
      let l = line.trim();
      // A table's row: its cells; the rule under its header: nothing.
      if (l.startsWith('|')) {
        const cells = l.split('|').map(c => c.trim()).filter(Boolean);
        return cells.every(c => /^[-: ]+$/.test(c)) ? '' : cells.join(' · ');
      }
      for (const mark of ['- ', '* ', '• ', '> ', '### ', '## ', '# ']) if (l.startsWith(mark)) { l = l.slice(mark.length); break; }
      return l;
    }).filter(Boolean).join(' ');
    const plain = flat.split('**').join('').split('`').join('');
    const a = Array.from(plain);
    return a.length > 220 ? a.slice(0, 219).join('') + '…' : plain;
  }

  // ── reading ──

  open(id: string) {
    this.openID = id;
    this.focusID = id;
    const d = this.decision(id);
    this.changed();
    if (d) this.markSeen(d);
    this.later(id);
  }
  close() { this.openID = undefined; this.changed(); }

  /** The message after (or before) the open one in the list on show. */
  step(delta: number) {
    const l = this.openID ? this.ordered.map(d => d.id) : this.rowIDs(this.rows);
    if (!l.length) return;
    const current = this.openID ?? this.focusID;
    let i = current ? l.indexOf(current) : -1;
    if (i < 0) i = delta > 0 ? -1 : l.length;
    const j = Math.min(Math.max(i + delta, 0), l.length - 1);
    if (this.openID) this.open(l[j]);
    else { this.focusID = l[j]; this.changed(); }
  }

  private markSeen(d: Decision) {
    if (this.seen[d.id] === d.signature) return;
    this.seen[d.id] = d.signature;
    this.persist();
    this.refresh();
  }

  async load(id: string, force = false): Promise<void> {
    const host = this.host;
    const d = this.decision(id) ?? this.putAway[id];
    if (!host || !d || !d.sessionID) return;
    const s = host.sessions().find(x => x.id === d.sessionID);
    if (!s) return;
    if (!force && this.details[id]?.signature === d.readKey) return;
    if (this.loading.has(id)) return;
    this.loading.add(id);
    this.changed();
    try {
      const items = await host.transcript(s);
      const read = this.details[id];
      const was = read?.signature === d.readKey ? read : undefined;
      let detail = DecisionInboxModel.detail(items, d.readKey, this.clock());
      if (!items.length) {
        // Not read: a conversation that asks or answered something has words
        // in it. A connection still coming up is the usual reason, and "it
        // says nothing" would stand for good for a finished turn.
        const m = this.missed.get(id);
        const tries = m?.key === d.readKey ? m.tries : 0;
        this.missed.set(id, { key: d.readKey, tries: tries + 1, until: this.clock() + DecisionInboxModel.retryAfter * 2 ** Math.min(tries, 4) });
        if (d.kind === 'turnDone') return;
        // What the last reading said of it stands; its screen is asked anew.
        if (was) {
          const kept = { ...was, readAt: this.clock() };
          if (was.questions.length) { this.details = { ...this.details, [id]: kept }; return; }
          detail = { ...kept, prompt: undefined, failure: undefined, screenMissed: false };
        }
      } else this.missed.delete(id);
      if (d.kind !== 'turnDone' && d.kind !== 'taskAsk' && !detail.questions.length) {
        const screen = await host.screen(s);
        if (screen != null) {
          const st = classify(screen, s.tool);
          if (st?.t === 'prompt' && st.p.kind !== 'notice') detail.prompt = st.p;
          else if (st?.t === 'failure' && failureStands(st.f, items, screenShowsBusy(screen))) detail.failure = st.f;
        } else {
          // A capture that failed (a timeout) says nothing changed: keep what
          // the last reading of this key saw. Otherwise its signature drops
          // the dialog and a dismissal of it no longer matches.
          if (was && !was.questions.length) {
            detail.prompt = was.prompt; detail.failure = was.failure; detail.screenMissed = was.screenMissed;
          } else detail.screenMissed = true;
        }
      }
      this.details = { ...this.details, [id]: detail };
    } finally {
      this.loading.delete(id);
      this.changed();
    }
    this.refresh();
    this.changed();
    if (this.openID === id) { const now = this.decision(id); if (now) this.markSeen(now); }
  }

  /** The last turns, the message that asks, and a question round still open at the end. */
  static detail(items: TranscriptItem[], signature: string, readAt = Date.now(), earlierTurns = 6): DecisionDetail {
    const d: DecisionDetail = { earlier: [], questions: [], charts: [], answeredHost: false, signature, readAt };
    let end = items.length;
    const round: TranscriptQuestion[] = [];
    while (end > 0) {
      const k = items[end - 1].kind;
      if (k.t === 'question' && !questionResolved(k.q)) {
        round.unshift(k.q); d.askedAt = items[end - 1].timestamp ?? d.askedAt; end--; continue;
      }
      if (k.t === 'thinking' || k.t === 'todo') { end--; continue; }
      break;
    }
    d.questions = round;
    const tail = items.slice(0, end);
    let lastUser = -1;
    for (let i = tail.length - 1; i >= 0; i--) if (tail[i].kind.t === 'userText') { lastUser = i; break; }
    const turn = tail.slice(lastUser + 1);
    if (lastUser >= 0) {
      const k = tail[lastUser].kind;
      if (k.t === 'userText' && turn.some(x => x.kind.t === 'assistantText')) d.answeredHost = DecisionInboxModel.isHostLine(k.text);
    }
    for (let i = turn.length - 1; i >= 0; i--) {
      const k = turn[i].kind;
      if (k.t === 'assistantText') { d.message = k.text; d.messageAt = turn[i].timestamp; break; }
    }
    d.charts = turn.flatMap(x => {
      const shown = x.kind.t === 'toolUse' ? displayRequest(x.kind.name, x.kind.detail) : null;
      return shown?.kind === 'chart' ? [shown] : [];
    }).slice(-4);
    const before = lastUser >= 0 ? tail.slice(0, lastUser + 1) : [];
    const convo = before.filter(it => {
      const k = it.kind;
      if (k.t === 'userText') return !k.text.startsWith(SWITCHBOARD_PREFIX) && !k.text.startsWith(DELEGATION_PREFIX);
      return k.t === 'assistantText';
    });
    const turns: TranscriptItem[] = [];
    let pendingAgent: TranscriptItem | undefined;
    for (const it of convo) {
      if (it.kind.t === 'userText') { if (pendingAgent) { turns.push(pendingAgent); pendingAgent = undefined; } turns.push(it); }
      else pendingAgent = it;
    }
    if (pendingAgent) turns.push(pendingAgent);
    d.earlier = turns.slice(-earlierTurns * 2);
    return d;
  }

  private prefetch() {
    if (this.prefetching) return;
    const now = this.clock();
    // Put away is read again too: the next ask in its turn is new.
    const away = Object.values(this.putAway).sort((a, b) => b.at - a.at);
    // Read once further down than what's read again: what groups them is in
    // what they say.
    const unread = this.needsYou.slice(8, 68).filter(d => this.details[d.id]?.signature !== d.readKey);
    const todo = [...this.needsYou.slice(0, 8), ...away, ...unread].filter(d => {
      if (!d.sessionID || d.kind === 'taskAsk' || this.loading.has(d.id)) return false;
      const m = this.missed.get(d.id);
      if (m?.key === d.readKey && now < m.until) return false;
      const read = this.details[d.id];
      if (!read || read.signature !== d.readKey) return true;
      return d.kind !== 'turnDone' && now - read.readAt > DecisionInboxModel.rereadAfter;
    });
    // The one read longest ago (unread first): always the first in line came
    // round again before the last had its turn, and an older put-away
    // session's next question stayed hidden (Finding: "Fixed polling order
    // can indefinitely hide follow-up questions in older dismissed sessions").
    const lastRead = (d: Decision) => {
      const read = this.details[d.id];
      return !read || read.signature !== d.readKey ? -Infinity : read.readAt;
    };
    const first = todo.reduce<Decision | undefined>((a, d) => (a === undefined || lastRead(d) < lastRead(a) ? d : a), undefined);
    if (!first) return;
    this.prefetching = true;
    void Promise.resolve().then(() => this.load(first.id, true)).finally(() => {
      this.prefetching = false;
      // The next one not read yet, at once: rows folding one a second would
      // never sit still.
      if (this.details[first.id]?.signature === first.readKey && unread.some(d => d.id !== first.id)) this.prefetch();
    });
  }

  // ── answering ──

  /** Put it away: out of For you until something new comes in. */
  dismiss(id: string) {
    const d = this.decision(id);
    if (!d || d.kind === 'consent') return;
    const unread = d.sessionID !== undefined && d.kind !== 'turnDone' && this.details[id]?.signature !== d.readKey;
    this.dismissed[id] = unread ? `${DecisionInboxModel.unreadMark}${d.readKey}@${this.clock() / 1000}` : d.signature;
    this.persist();
    if (d.sessionID) this.host?.markRead(d.sessionID);
    this.resolve(d);
    if (unread) this.later(id);
  }

  private resolve(d: Decision) {
    this.resolved = [{ decision: d, at: this.clock() }, ...this.resolved.filter(r => r.decision.id !== d.id)];
    const next = this.nextAfter(d.id);
    if (this.openID === d.id) this.openID = next;
    this.refresh();
    this.changed();
  }

  private nextAfter(id: string): string | undefined {
    const l = this.ordered;
    const i = l.findIndex(d => d.id === id);
    if (i < 0) return undefined;
    if (i + 1 < l.length) return l[i + 1].id;
    return i > 0 ? l[i - 1].id : undefined;
  }

  async reply(id: string, text: string): Promise<boolean> {
    const t = text.trim();
    const host = this.host, d = this.decision(id);
    if (!t || !host || !d) return false;
    return this.act(d, async () => {
      if (d.taskID) {
        if (!await host.answerTask(d.taskID, d.askID, t)) throw new InboxError("The task's agent didn't take the answer — it may have asked again.");
        return;
      }
      const s = d.sessionID ? host.sessions().find(x => x.id === d.sessionID) : undefined;
      if (!s) throw new InboxError('That session is gone.');
      await host.send(s, t);
      host.markRead(s.id);
    });
  }

  /** `round`: the questions the picks were made on. A reading since that
   *  brought another round (as many questions) refuses them: an option's
   *  number means another answer there. */
  /** Whether decision `id`'s questions can be answered in words. */
  takesWords(id: string): boolean {
    const d = this.decision(id);
    const s = d?.sessionID ? this.host?.sessions().find(x => x.id === d.sessionID) : undefined;
    return !!s && takesWords(s.tool);
  }

  /** `texts[i]`: question i answered in words instead (takesWords). */
  async answer(id: string, picks: number[][], round?: TranscriptQuestion[], texts: (string | null | undefined)[] = []): Promise<boolean> {
    const host = this.host, d = this.decision(id);
    const s = d?.sessionID ? host?.sessions().find(x => x.id === d.sessionID) : undefined;
    const qs = this.details[id]?.questions;
    if (!host || !d || !s || !qs?.length) return false;
    if (round && !DecisionInboxModel.sameRound(round, qs)) {
      this.errors = { ...this.errors, [id]: 'The agent asked something else since — here is what it asks now.' };
      this.changed();
      return false;
    }
    const words = takesWords(s.tool) ? texts : [];
    const why = words.map(t => t != null ? overLimit(t) : null).find(w => w != null);
    if (why) {
      this.errors = { ...this.errors, [id]: why };
      this.changed();
      return false;
    }
    const keys = answerKeys(qs, picks, words);
    if (!keys.length) return false;
    return this.act(d, async () => {
      const changed = () => new InboxError('The agent asked something else since — here is what it asks now.');
      const still = DecisionInboxModel.detail(await host.transcript(s), d.readKey).questions;
      if (!DecisionInboxModel.sameRound(still, qs)) { this.later(id); throw changed(); }
      const screen = await host.screen(s);
      if (screen == null || !DecisionInboxModel.pickerShows(qs[0], screen, s.tool)) { this.later(id); throw changed(); }
      await host.answerQuestions(s, keys);
      host.markRead(s.id);
    });
  }

  static sameRound(a: TranscriptQuestion[], b: TranscriptQuestion[]): boolean {
    return a.length === b.length && a.every((x, i) => {
      const y = b[i];
      return x.question === y.question && x.multiSelect === y.multiSelect
        && JSON.stringify(x.options.map(o => o.label)) === JSON.stringify(y.options.map(o => o.label));
    });
  }

  /** The question's own options are on screen, and no other dialog in front. */
  static pickerShows(q: TranscriptQuestion, screen: string, agent?: string): boolean {
    const norm = (t: string) => t.toLowerCase().split(/\s+/u).filter(Boolean).join(' ');
    const rows: string[] = [];
    for (const line of screen.split(/\r\n|\r|\n/)) {
      let l = line.replace(/^[ │|❯›>*☐☒✔[\]]+/u, '');
      const digits = /^\p{N}+/u.exec(l)?.[0] ?? '';
      if (!digits) continue;
      l = l.slice(digits.length);
      if (!l.startsWith('.')) continue;
      l = l.slice(1).replace(/^[ [\]✔☐☒]+/u, '');
      rows.push(norm(l));
    }
    const labels = q.options.map(o => norm(Array.from(o.label).slice(0, 24).join('')));
    const whole = q.options.map(o => norm(o.label));
    if (!labels.length || !labels.every((lab, i) => {
      const full = whole[i];
      return lab !== '' && rows.some(r => Array.from(full).length > 24 ? r.startsWith(lab) : r === full);
    })) return false;
    const st = classify(screen, agent);
    if (st?.t === 'prompt') {
      const p = st.p;
      if (p.kind === 'notice') return true;
      if (p.kind === 'checklist') {
        const mine = new Set(q.options.map(o => norm(o.label)));
        return q.multiSelect && p.options.every(o => mine.has(norm(o.label)));
      }
      return false;
    }
    return true;
  }

  async pick(id: string, index: number): Promise<boolean> {
    const host = this.host, d = this.decision(id);
    const s = d?.sessionID ? host?.sessions().find(x => x.id === d.sessionID) : undefined;
    const shown = this.details[id]?.prompt;
    if (!host || !d || !s || !shown) return false;
    return this.act(d, async () => {
      const screen = await host.screen(s);
      const st = screen != null ? classify(screen, s.tool) : null;
      if (st?.t !== 'prompt' || !DecisionInboxModel.sameDialog(st.p, shown)) {
        this.later(id);
        throw new InboxError("The agent's screen changed — here is what it shows now.");
      }
      const now = st.p;
      await host.pressKeys(s, now.kind === 'trust' ? now.trustKeys : keysPicking(now, index));
      host.markRead(s.id);
    });
  }

  static sameDialog(a: TerminalPrompt, b: TerminalPrompt): boolean {
    if (a.kind === 'trust' && !a.detail) return false;
    return a.kind === b.kind && a.title === b.title && a.detail === b.detail
      && JSON.stringify(a.options.map(o => o.label)) === JSON.stringify(b.options.map(o => o.label))
      && JSON.stringify(a.options.map(o => o.detail ?? null)) === JSON.stringify(b.options.map(o => o.detail ?? null));
  }

  async decline(id: string): Promise<boolean> {
    const host = this.host, d = this.decision(id);
    const s = d?.sessionID ? host?.sessions().find(x => x.id === d.sessionID) : undefined;
    const shown = this.details[id]?.prompt;
    if (!host || !d || !s || !shown) return false;
    return this.act(d, async () => {
      const screen = await host.screen(s);
      const st = screen != null ? classify(screen, s.tool) : null;
      if (st?.t !== 'prompt' || !DecisionInboxModel.sameDialog(st.p, shown)) {
        this.later(id);
        throw new InboxError("The agent's screen changed — here is what it shows now.");
      }
      await host.pressKeys(s, ['Escape']);
    });
  }

  choose(id: string, choice: number): boolean {
    const host = this.host, d = this.decision(id);
    if (!host || !d || !d.consentID) return false;
    if (!host.answerConsent(d.consentID, choice)) {
      this.errors = { ...this.errors, [id]: 'That question was already answered, or its time ran out.' };
      this.refresh();
      this.changed();
      return false;
    }
    const { [id]: _, ...rest } = this.errors;
    this.errors = rest;
    this.resolve(d);
    return true;
  }

  // ── answering a group ──

  /** The messages of `g` its answer goes to. */
  chosen(g: DecisionGroup): Decision[] { return g.members.filter(d => !this.skipped.has(d.id)); }

  /** Give `action` to every chosen message of `g`, once Undo has had its
   *  time. An answer still held from before goes out now. */
  answerGroup(g: DecisionGroup, action: GroupAction) {
    const members = this.chosen(g).filter(d => !this.sending.has(d.id));
    if (!members.length) return;
    const was = this.batch;
    if (was && !was.sending) { this.cancelBatchTimer(); this.commit(was); }
    const b: InboxBatch = { id: ++this.batchSeq, members, action, sending: false, left: members.length, failed: 0 };
    this.batch = b;
    for (const d of members) this.held.set(d.id, d);
    this.groupReply = undefined;
    this.refresh();
    this.changed();
    this.batchTimer = setTimeout(() => { this.batchTimer = null; this.commit(b); }, this.undoWindow);
  }

  /** Take back the answer that's still held. */
  undoBatch() {
    const b = this.batch;
    if (!b || b.sending) return;
    this.cancelBatchTimer();
    for (const d of b.members) this.held.delete(d.id);
    this.batch = undefined;
    this.refresh();
    this.changed();
  }

  clearBatch() { if (this.batch?.left === 0) { this.batch = undefined; this.changed(); } }

  private cancelBatchTimer() { if (this.batchTimer) clearTimeout(this.batchTimer); this.batchTimer = null; }

  private commit(b: InboxBatch) {
    if (!b.members.some(d => this.held.has(d.id))) return;
    if (this.batch?.id === b.id) this.batch = { ...this.batch, sending: true };
    this.refresh();
    this.changed();
    for (const d of b.members) void this.give(b, d);
  }

  private async give(b: InboxBatch, d: Decision) {
    let ok = true;
    // Gone meanwhile (it went on by itself): nothing to answer.
    const now = this.held.get(d.id);
    if (now) {
      if (now.signature !== d.signature) {
        this.errors = { ...this.errors, [d.id]: 'The agent asked something else since — here is what it asks now.' };
        ok = false;
      } else {
        const a = b.action;
        switch (a.t) {
          case 'done': this.dismiss(d.id); break;
          case 'reply': ok = await this.reply(d.id, a.text); break;
          case 'answer': ok = await this.answer(d.id, [[a.index]], this.details[d.id]?.questions); break;
          case 'pick': {
            // Its own number for the same words.
            const o = this.details[d.id]?.prompt?.options.find(x => x.label === a.label);
            ok = o ? await this.pick(d.id, o.index) : false;
            break;
          }
        }
      }
    }
    this.held.delete(d.id);
    this.refresh();
    if (this.batch?.id !== b.id) { this.changed(); return; }
    this.batch = { ...this.batch, left: this.batch.left - 1, failed: this.batch.failed + (ok ? 0 : 1) };
    this.changed();
    if (this.batch.left !== 0) return;
    // Said, then out of the way (a failure stays longer).
    setTimeout(() => { if (this.batch?.id === b.id) this.clearBatch(); }, this.batch.failed > 0 ? 8000 : 1000);
  }

  /** Read it again on the next turn (Swift's `Task { await load(…) }`):
   *  never ahead of the caller's own code. */
  private later(id: string) { void Promise.resolve().then(() => this.load(id, true)); }

  private async act(d: Decision, body: () => Promise<void>): Promise<boolean> {
    if (this.sending.has(d.id)) return false;
    this.sending.add(d.id);
    this.changed();
    try {
      await body();
      const { [d.id]: _, ...rest } = this.errors;
      this.errors = rest;
      this.dismissed[d.id] = d.signature;
      this.persist();
      this.resolve(d);
      return true;
    } catch (e: any) {
      this.errors = { ...this.errors, [d.id]: e?.message ?? String(e) };
      return false;
    } finally {
      this.sending.delete(d.id);
      this.changed();
    }
  }
}

function base(d: Omit<Decision, 'choices' | 'readKey'> & Partial<Pick<Decision, 'choices' | 'readKey'>>): Decision {
  return { choices: [], readKey: '', ...d } as Decision;
}

/** Swift's String.count of an optional (grapheme clusters ≈ code points here). */
function swiftCount(s: string | undefined): number {
  if (!s) return 0;
  try {
    const seg = new (Intl as any).Segmenter(undefined, { granularity: 'grapheme' });
    let n = 0; for (const _ of seg.segment(s)) n++;
    return n;
  } catch { return Array.from(s).length; }
}

function promptHeadlineOf(p: TerminalPrompt): string {
  switch (p.kind) {
    case 'trust': return 'The agent is waiting for you to trust this folder';
    case 'login': return 'Sign in to Claude';
    case 'picker': case 'checklist': return p.title || 'The agent is asking';
    default: return p.title;
  }
}

function same(a: Decision[], b: Decision[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (JSON.stringify(a[i]) !== JSON.stringify(b[i])) return false;
  return true;
}

/** TranscriptQuestion.answerKeys (ClaudeTranscriptView.swift): a
 *  single-select takes its pick by its number (Claude Code 2.1 commits a
 *  digit at once, whatever row the cursor is on, and moves on: arrows from
 *  the first row picked the wrong option once the cursor had moved in the
 *  terminal); a multi-select toggles digits, then Right; a round of
 *  several, or a multi-select, ends on its Submit tab: Enter. A lone
 *  single-select's digit is followed by its confirm key (confirmKey). */
/** Which round this is, for picks made on it: its questions, their
 *  options, single or multi. The same question asked again with other
 *  options is another round, and starts its picks over. */
export function roundKey(qs: TranscriptQuestion[]): string {
  return qs.map(q => [q.multiSelect ? 'm' : 's', q.question, ...q.options.map(o => o.label)].join('\u001e')).join('\u001f');
}

/** Whether an agent's picker takes an answer in words, which these keys
 *  can type into: Claude Code's ("Type something else", the row after its
 *  options). TranscriptQuestion.takesWords. */
export function takesWords(agent?: string | null): boolean { return agent === 'claude'; }

/** `texts[i]`: question i answered in words instead, typed into the row
 *  after its options (focused by its number), then Enter. No keys when one
 *  is over the limit: nothing sent rather than its beginning (callers say
 *  why, overLimit). */
export function answerKeys(questions: TranscriptQuestion[], picks: number[][], texts: (string | null | undefined)[] = []): string[] {
  if (texts.some(t => t != null && overLimit(t) != null)) return [];
  const keys: string[] = [];
  questions.forEach((q, i) => {
    const sel = [...(picks[i] ?? [])].sort((a, b) => a - b);
    const t = texts[i];
    const text = t != null ? textKey(t) : null;
    if (q.multiSelect) {
      keys.push(...sel.map(s => String(s + 1)));
      if (text) keys.push(String(q.options.length + 1), text, 'Enter', 'Enter');
      else keys.push('Right');
    } else if (text) {
      keys.push(String(q.options.length + 1), text, 'Enter');
    } else if (sel.length) {
      keys.push(String(sel[0] + 1));
      // A lone question: 2.1 is answered by the digit; an older picker only
      // moved to it and waits for Enter (confirmKey).
      const confirm = questions.length === 1 && q.options[sel[0]] ? confirmKey(q.options[sel[0]].label) : null;
      if (confirm) keys.push(confirm);
    }
  });
  if (keys.length && (questions.length > 1 || questions[0]?.multiSelect)) keys.push('Enter');
  return keys;
}

// Re-exported for the view (and tests).
export { normalize, liveMenu, matches };
