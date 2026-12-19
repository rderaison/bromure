// TranscriptIndicators.swift: the chat's markers of time and of what's new —
// day / pause markers between rows, the "New" divider, the "While you were
// away" summary, the floating scrub label, and how far each chat was read.

import type { TranscriptItem } from '../transcript/types';
import type { Row } from './rows';

// ── Time markers (TranscriptTimeline) ────────────────────────────────────

export interface TimeMarker { kind: 'day' | 'time'; date: number }

/** A pause this long within a day earns a marker of its own. */
export const MARKER_GAP_MS = 30 * 60 * 1000;

export function rowDate(r: Row): number | undefined {
  if (r.t === 'item') return r.item.timestamp;
  if (r.t === 'activity') return r.items[0]?.timestamp;
  return undefined;
}

export const sameDay = (a: number, b: number) => {
  const x = new Date(a), y = new Date(b);
  return x.getFullYear() === y.getFullYear() && x.getMonth() === y.getMonth() && x.getDate() === y.getDate();
};

const isUserRow = (r: Row) => r.t === 'item' && r.item.kind.t === 'userText';

/** Row id → the marker above it: where the day changes (and at the top), and
 *  after a long pause unless the row is a message of yours (its header says
 *  the time). Rows with no time are stepped over. */
export function timeMarkers(rows: Row[]): Map<string, TimeMarker> {
  const out = new Map<string, TimeMarker>();
  let last: number | undefined;
  for (const r of rows) {
    const d = rowDate(r);
    if (d == null) continue;
    if (last != null) {
      if (!sameDay(last, d)) out.set(r.id, { kind: 'day', date: d });
      else if (d - last >= MARKER_GAP_MS && !isUserRow(r)) out.set(r.id, { kind: 'time', date: d });
    } else out.set(r.id, { kind: 'day', date: d });
    last = d;
  }
  return out;
}

export function dayLabel(date: number, now = Date.now()): string {
  if (sameDay(date, now)) return 'Today';
  const y = new Date(now); y.setDate(y.getDate() - 1);
  if (sameDay(date, y.getTime())) return 'Yesterday';
  const sameYear = new Date(date).getFullYear() === new Date(now).getFullYear();
  return new Date(date).toLocaleDateString([], sameYear
    ? { weekday: 'long', month: 'short', day: 'numeric' }
    : { weekday: 'long', month: 'short', day: 'numeric', year: 'numeric' });
}

export const timeLabel = (date: number) => new Date(date).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });

/** The floating label while scrolling back: the day, and the time in it. */
export const scrubLabel = (date: number, now = Date.now()) => dayLabel(date, now) + ' · ' + timeLabel(date);

/** BeautifiedSessionView.scrubDate: only messages (yours, the agent's) place the label. */
export function scrubDate(item: TranscriptItem): number | undefined {
  return item.kind.t === 'userText' || item.kind.t === 'assistantText' ? item.timestamp : undefined;
}

// ── What's new (UnseenSummary) ───────────────────────────────────────────

export interface UnseenSummary {
  since: number;
  replies: number;
  steps: number;
  /** The newest reply's opening words. */
  latest?: string;
  /** The first new item with a row of its own (not a plan or a question). */
  firstItemIndex?: number;
}

/** nil when there's nothing new; your own messages don't count. */
export function computeUnseen(items: TranscriptItem[], since: number): UnseenSummary | null {
  let first: number | undefined;
  let anything = false, replies = 0, steps = 0;
  let latest: string | undefined;
  items.forEach((item, i) => {
    const t = item.timestamp;
    if (t == null || !(t > since)) return;
    const k = item.kind;
    if (k.t === 'userText') return;
    if (k.t === 'assistantText') { replies++; latest = unseenExcerpt(k.text) ?? latest; }
    else if (k.t === 'toolUse') steps++;
    anything = true;
    if (k.t !== 'todo' && k.t !== 'question' && first == null) first = i;
  });
  if (!anything) return null;
  return { since, replies, steps, latest, firstItemIndex: first };
}

const TRIM = new Set([...'#>*_`-• ', '\t']);
/** The first line that says something, without its markdown marks. */
export function unseenExcerpt(text: string): string | undefined {
  for (const raw of text.split(/\r\n|\r|\n/)) {
    if (!raw) continue;
    let a = 0, b = raw.length;
    while (a < b && (TRIM.has(raw[a]) || /\s/.test(raw[a]))) a++;
    while (b > a && (TRIM.has(raw[b - 1]) || /\s/.test(raw[b - 1]))) b--;
    const line = raw.slice(a, b).replaceAll('**', '').replaceAll('`', '');
    if (line) return line;
  }
  return undefined;
}

/** The row the "New" divider goes above. */
export function firstNewRow(rows: Row[], since: number): string | undefined {
  for (const r of rows) {
    if (r.t === 'item') {
      if (r.item.kind.t === 'userText') continue;
      if (r.item.timestamp != null && r.item.timestamp > since) return r.id;
    } else if (r.t === 'activity') {
      if (r.items.some(i => (i.timestamp ?? -Infinity) > since)) return r.id;
    }
  }
  return undefined;
}

export function unseenCounts(s: UnseenSummary): string {
  const parts: string[] = [];
  if (s.replies > 0) parts.push(s.replies === 1 ? '1 reply' : `${s.replies} replies`);
  if (s.steps > 0) parts.push(s.steps === 1 ? '1 step' : `${s.steps} steps`);
  return parts.length ? parts.join(' · ') : 'New activity';
}

export const sameSummary = (a: UnseenSummary | null, b: UnseenSummary | null) =>
  a === b || (!!a && !!b && a.since === b.since && a.replies === b.replies && a.steps === b.steps
    && a.latest === b.latest && a.firstItemIndex === b.firstItemIndex);

// ── How far each chat was read (ChatSeenStore) ───────────────────────────

export interface SeenBackend { read(): Record<string, number>; write(all: Record<string, number>): void }

const SEEN_KEY = 'bromure.chat.seenUpTo';
export const localSeenBackend: SeenBackend = {
  read() { try { return JSON.parse(localStorage.getItem(SEEN_KEY) || '{}') ?? {}; } catch { return {}; } },
  write(all) { try { localStorage.setItem(SEEN_KEY, JSON.stringify(all)); } catch {} },
};

/** Per session, the transcript time read up to (this device's UI state). */
export class ChatSeenStore {
  constructor(private backend: SeenBackend = localSeenBackend, private limit = 300) {}
  seen(id: string): number | undefined {
    const v = this.backend.read()[id];
    return typeof v === 'number' ? v : undefined;
  }
  /** Only ever forward; the oldest entries make way past `limit`. */
  note(id: string, upTo: number) {
    const all = { ...this.backend.read() };
    if (!((all[id] ?? 0) < upTo)) return;
    all[id] = upTo;
    const keys = Object.keys(all);
    if (keys.length > this.limit) {
      for (const k of keys.sort((a, b) => all[a] - all[b]).slice(0, keys.length - this.limit)) delete all[k];
    }
    this.backend.write(all);
  }
}

/** ChatArrivalTracker: what's been seen moves on only while the chat is in
 *  front of the user with its end on screen; arriving (the chat opening, or
 *  coming back to the app) is when what's new is reported. */
export class ChatArrivalTracker {
  private armed = false;
  private wasActive = false;
  tick(id: string, items: TranscriptItem[], ready: boolean, active: boolean, atEnd: boolean, store: ChatSeenStore): UnseenSummary | null {
    let newest: number | undefined;
    for (let i = items.length - 1; i >= 0; i--) if (items[i].timestamp != null) { newest = items[i].timestamp; break; }
    if (!ready || newest == null) { this.wasActive = active; return null; }
    let found: UnseenSummary | null = null;
    const arriving = !this.armed || (active && !this.wasActive);
    const seen = store.seen(id);
    if (arriving && seen != null) found = computeUnseen(items, seen);
    // A chat never seen before starts here: all of it isn't "new".
    if (!this.armed && seen == null) store.note(id, newest);
    this.armed = true;
    this.wasActive = active;
    if (active && atEnd) store.note(id, newest);
    return found;
  }
}

/** How long the "While you were away" panel stays (not while hovered). */
export const WHILE_AWAY_SHOWN_MS = 3000;
/** The scrub label hides this long after scrolling stops. */
export const SCRUB_HIDE_MS = 1400;
