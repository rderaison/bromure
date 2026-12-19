import { describe, expect, it } from 'vitest';
import type { TranscriptItem } from '../transcript/types';
import { layoutRows } from './rows';
import {
  timeMarkers, computeUnseen, unseenExcerpt, firstNewRow, unseenCounts, ChatSeenStore, ChatArrivalTracker, dayLabel,
  type SeenBackend,
} from './indicators';

const MIN = 60_000;
const base = new Date(2026, 10, 4, 9, 0).getTime();
const user = (id: string, t: number, text = 'hi'): TranscriptItem => ({ id, kind: { t: 'userText', text }, timestamp: t });
const reply = (id: string, t: number, text = 'ok'): TranscriptItem => ({ id, kind: { t: 'assistantText', text }, timestamp: t });
const tool = (id: string, t: number): TranscriptItem => ({ id, kind: { t: 'toolUse', name: 'Bash', summary: 'ls', detail: '{}' }, timestamp: t });

function memory(): SeenBackend & { all: Record<string, number> } {
  const m = { all: {} as Record<string, number>, read: () => m.all, write: (a: Record<string, number>) => { m.all = a; } };
  return m;
}

describe('time markers', () => {
  it('marks the top, a new day, and a pause of 30 min unless it is your message', () => {
    const items = [user('u1', base), reply('r1', base + MIN), reply('r2', base + 31 * MIN + MIN), user('u2', base + 70 * MIN),
                   reply('r3', base + 24 * 60 * MIN)];
    const m = timeMarkers(layoutRows(items, new Set()).rows);
    expect(m.get('u1')?.kind).toBe('day');
    expect(m.has('r1')).toBe(false);
    expect(m.get('r2')?.kind).toBe('time');
    expect(m.has('u2')).toBe(false);
    expect(m.get('r3')?.kind).toBe('day');
  });
  it('day labels', () => {
    const now = new Date(2026, 10, 6, 12).getTime();
    expect(dayLabel(new Date(2026, 10, 6, 1).getTime(), now)).toBe('Today');
    expect(dayLabel(new Date(2026, 10, 5, 23).getTime(), now)).toBe('Yesterday');
    expect(dayLabel(new Date(2025, 10, 4).getTime(), now)).toMatch(/2025/);
  });
});

describe('what is new', () => {
  it('counts replies and steps after `since`, not your messages', () => {
    const items = [user('u', base), reply('a', base + MIN), user('u2', base + 2 * MIN), tool('t', base + 3 * MIN), reply('b', base + 4 * MIN, '## **Done** now\nmore')];
    const s = computeUnseen(items, base + MIN)!;
    expect(s.replies).toBe(1);
    expect(s.steps).toBe(1);
    expect(s.latest).toBe('Done now');
    expect(s.firstItemIndex).toBe(3);
    expect(unseenCounts(s)).toBe('1 reply · 1 step');
    expect(computeUnseen(items, base + 4 * MIN)).toBeNull();
    expect(unseenCounts({ since: 0, replies: 2, steps: 0 })).toBe('2 replies');
    expect(unseenCounts({ since: 0, replies: 0, steps: 0 })).toBe('New activity');
  });
  it('excerpt skips empty lines and marks', () => {
    expect(unseenExcerpt('\n\n- `x` item')).toBe('x item');
    expect(unseenExcerpt('   ')).toBeUndefined();
  });
  it('the divider goes above the first new non-user row', () => {
    const items = [user('u', base), reply('a', base + MIN), user('u2', base + 2 * MIN), tool('t', base + 3 * MIN), reply('b', base + 4 * MIN)];
    const rows = layoutRows(items, new Set()).rows;
    expect(firstNewRow(rows, base + MIN)).toBe('act:t');
  });
});

describe('seen store + arrival', () => {
  it('moves forward only and trims the oldest', () => {
    const b = memory();
    const s = new ChatSeenStore(b, 2);
    s.note('a', 10); s.note('a', 5);
    expect(s.seen('a')).toBe(10);
    s.note('b', 20); s.note('c', 30);
    expect(Object.keys(b.all).sort()).toEqual(['b', 'c']);
  });
  it('a never-seen chat starts fully seen; arriving with something new reports it', () => {
    const store = new ChatSeenStore(memory());
    const items = [user('u', base), reply('a', base + MIN)];
    const t1 = new ChatArrivalTracker();
    expect(t1.tick('s', items, true, true, false, store)).toBeNull();
    expect(store.seen('s')).toBe(base + MIN);
    const more = [...items, reply('b', base + 2 * MIN)];
    // Same tracker, still active: no new arrival.
    expect(t1.tick('s', more, true, true, false, store)).toBeNull();
    // Back to the app (inactive → active): an arrival.
    expect(t1.tick('s', more, true, false, false, store)).toBeNull();
    expect(t1.tick('s', more, true, true, true, store)?.replies).toBe(1);
    expect(store.seen('s')).toBe(base + 2 * MIN);
    // A fresh chat view of it: an arrival, nothing new.
    expect(new ChatArrivalTracker().tick('s', more, true, true, true, store)).toBeNull();
  });
  it('waits until ready', () => {
    const store = new ChatSeenStore(memory());
    const t = new ChatArrivalTracker();
    expect(t.tick('s', [reply('a', base)], false, true, true, store)).toBeNull();
    expect(store.seen('s')).toBeUndefined();
  });
});
