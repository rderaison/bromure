// Decisions inbox: what takes the same answer, answered at once -- a port of
// DecisionGroups.swift. Keep it in step with the Swift.
//
// Many agents make many messages but few decisions: five approvals of the
// same kind, six turns that end on "shall I go on?". Messages one answer
// settles fold into one row of the list; opened, the row shows every
// message in it, and its bar answers them all. Nothing goes out for a few
// seconds (Undo), and each answer is then given the way the reader gives
// it: only while that agent still asks what was on show.
//
// Told apart by what the app knows (the kind, the dialog's title, the
// question and its options, whether a turn ends on a question), never by
// the words of a message. A question Bromure itself asks (`consent`) and a
// board task's are always answered one by one.

import type { Decision, DecisionDetail, Priority } from './model';
import { cardHighlight, type TerminalPrompt } from './screen';

export type GroupKind = 'approval' | 'question' | 'signIn' | 'limit' | 'unreachable' | 'goAhead' | 'finished';

export const GROUP_TITLE: Record<GroupKind, string> = {
  approval: 'Approvals', question: 'Same question', signIn: 'Signed out', limit: 'Usage limit reached',
  unreachable: 'Provider unreachable', goAhead: 'Waiting for your go-ahead', finished: 'Finished',
};

/** What the bar's buttons do to every message of the group. */
export type GroupAction =
  /** The dialog's highlighted option, by its words. */
  | { t: 'pick'; label: string }
  /** Option `index` of the question, by its words. */
  | { t: 'answer'; index: number; label: string }
  | { t: 'reply'; text: string }
  | { t: 'done' };

/** Messages one answer settles. */
export interface DecisionGroup {
  /** Stable while its kind of message waits: "g:<kind>:<what they share>". */
  id: string;
  kind: GroupKind;
  members: Decision[];
  /** What the bar offers first, in order (empty: only Reply and Done). */
  actions: GroupAction[];
}

export const groupUnread = (g: DecisionGroup) => g.members.some(d => d.unread);
export const groupAt = (g: DecisionGroup) => Math.max(...g.members.map(d => d.at));
export const groupPriority = (g: DecisionGroup): Priority => Math.max(...g.members.map(d => d.priority)) as Priority;
/** One written answer makes sense for all. */
export const takesReply = (g: DecisionGroup) => ['goAhead', 'finished', 'limit', 'unreachable'].includes(g.kind);

/** Fewer than this are listed one by one. Finished turns are worth reading:
 *  they fold later. */
export const least = (k: GroupKind) => (k === 'finished' ? 3 : 2);

/** A row of the inbox's list. */
export type InboxRow = { t: 'one'; d: Decision } | { t: 'group'; g: DecisionGroup };
export const rowID = (r: InboxRow) => (r.t === 'one' ? r.d.id : r.g.id);
export const rowIsAsk = (r: InboxRow) => (r.t === 'one' ? r.d.kind !== 'turnDone' : r.g.members.some(d => d.kind !== 'turnDone'));

/** What `d` shares with the messages the same answer would settle;
 *  undefined: it's answered on its own. */
export function groupKey(d: Decision, detail: DecisionDetail | undefined, oneLine: (s: string) => string): { kind: GroupKind; key: string } | undefined {
  const tool = d.tool ?? '';
  const read = detail && detail.signature === d.readKey && !detail.screenMissed ? detail : undefined;
  switch (d.kind) {
    case 'consent': case 'taskAsk':
      return undefined;
    case 'signIn':
      return { kind: 'signIn', key: tool };
    case 'failure':
      return d.cause ? { kind: d.cause, key: tool } : undefined;
    case 'question': case 'approval': {
      if (!read) return undefined;
      const q = read.questions[0];
      if (read.questions.length === 1 && !q.multiSelect && q.options.length >= 2 && q.options.length <= 4) {
        return { kind: 'question', key: [q.question, ...q.options.map(o => o.label)].join('\u001f') };
      }
      const p = read.prompt;
      if (read.questions.length || !p || p.kind !== 'picker' || !p.detail) return undefined;
      const label = highlighted(p);
      return label === undefined ? undefined : { kind: 'approval', key: [tool, p.title, label].join('\u001f') };
    }
    case 'turnDone': {
      const m = read?.message;
      if (m == null) return undefined;
      return { kind: closingQuestion(m, oneLine) != null ? 'goAhead' : 'finished', key: '' };
    }
  }
}

/** The words of the option Return picks (never a "don't ask again" one). */
export function highlighted(p: TerminalPrompt): string | undefined {
  const h = cardHighlight(p);
  return h === undefined ? undefined : p.options.find(o => o.index === h)?.label;
}

const MARKS = new Set(['?', '？', '؟']);
const STOPS = new Set(['.', '!', '。', '！']);
const TRIM = new Set([' ', '\t', '*', '_', '`', '"', '”', '»', ')']);
const isWS = (c: string) => /\s/u.test(c);

/** The question a message ends on, one line: its last line of prose ends on
 *  a question mark, of any script (Greek's ";" aside: it's also a
 *  semicolon). Its last sentence only. */
export function closingQuestion(message: string, oneLine: (s: string) => string): string | undefined {
  const lines = message.split(/\r\n|[\n\r\u000b\u000c\u0085\u2028\u2029]/);
  const line = [...lines].reverse().find(l => !Array.from(l).every(isWS));
  if (line === undefined) return undefined;
  const text = Array.from(line);
  while (text.length && TRIM.has(text[0])) text.shift();
  while (text.length && TRIM.has(text[text.length - 1])) text.pop();
  const last = text[text.length - 1];
  if (last === undefined || !MARKS.has(last)) return undefined;
  const body = text.length - 1;
  let start = 0;
  for (let i = 0; i < body; i++) {
    const c = text[i];
    if (!STOPS.has(c) && !MARKS.has(c)) continue;
    // "v5.8" and "app.ts" hold no sentence's end.
    const next = i + 1;
    if (next < body && (isWS(text[next]) || c.charCodeAt(0) > 0x7f)) start = next;
  }
  return oneLine(text.slice(start).join(''));
}

/** The list's rows: groups where their first message stood, the rest as
 *  they were. */
export function groupRows(list: Decision[], details: Record<string, DecisionDetail>, oneLine: (s: string) => string): InboxRow[] {
  const byID = new Map<string, { kind: GroupKind; members: Decision[] }>();
  const ids: (string | undefined)[] = [];
  for (const d of list) {
    const k = groupKey(d, details[d.id], oneLine);
    const id = k ? `g:${k.kind}:${k.key}` : undefined;
    ids.push(id);
    if (k && id) {
      const g = byID.get(id) ?? { kind: k.kind, members: [] };
      g.members.push(d);
      byID.set(id, g);
    }
  }
  const out: InboxRow[] = [];
  const placed = new Set<string>();
  list.forEach((d, i) => {
    const id = ids[i];
    const g = id ? byID.get(id) : undefined;
    if (!id || !g || g.members.length < least(g.kind)) { out.push({ t: 'one', d }); return; }
    if (placed.has(id)) return;
    placed.add(id);
    out.push({ t: 'group', g: { id, kind: g.kind, members: g.members, actions: actions(g.kind, details[g.members[0].id]) } });
  });
  return out;
}

function actions(kind: GroupKind, first: DecisionDetail | undefined): GroupAction[] {
  switch (kind) {
    case 'approval': {
      const label = first?.prompt ? highlighted(first.prompt) : undefined;
      return label === undefined ? [] : [{ t: 'pick', label }];
    }
    case 'question':
      return (first?.questions[0]?.options ?? []).map((o, index) => ({ t: 'answer', index, label: o.label }));
    case 'limit': case 'unreachable':
      return [{ t: 'reply', text: 'Please try again.' }];
    case 'goAhead':
      return [{ t: 'reply', text: 'Yes, go ahead.' }];
    case 'finished':
      return [{ t: 'done' }];
    case 'signIn':
      return [];
  }
}

/** One answer on its way to several messages, held for its Undo first. */
export interface InboxBatch {
  id: number;
  /** As they stood when the user answered: each is answered only while it
   *  still says that. */
  members: Decision[];
  action: GroupAction;
  /** Undo is over: the answers are going out. */
  sending: boolean;
  /** Not answered yet. */
  left: number;
  failed: number;
}

/** What the note says of a batch. */
export function batchSaid(b: InboxBatch): string {
  const n = b.members.length;
  if (b.failed > 0 && b.left === 0) return `${b.failed} not answered. They are back in the list.`;
  switch (b.action.t) {
    case 'done': return `${n} marked as done`;
    case 'reply': return `Reply to ${n} agents`;
    case 'pick': case 'answer': return `“${b.action.label}” to ${n} agents`;
  }
}
