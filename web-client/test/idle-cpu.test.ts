import { describe, it, expect, vi, afterEach } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';
import { keepUnchanged, equal } from '../src/features/stage/transcript/identity';
import type { TranscriptItem } from '../src/features/stage/transcript/types';
import { archivedSessions } from '../src/features/sidebar/model';

// What keeps the client quiet at rest: rows that didn't change keep their
// objects; the window says when no one can see it or it isn't focused; the
// endless decorations' rates and rests are in one place.

const item = (id: string, text: string, timestamp = 1): TranscriptItem => ({ id, kind: { t: 'assistantText', text }, timestamp });

describe('a transcript parsed again', () => {
  it('keeps the objects of the rows that say the same', () => {
    const prev = [item('a', 'one'), item('b', 'two')];
    const next = [item('a', 'one'), item('b', 'two'), item('c', 'three')];
    const out = keepUnchanged(prev, next);
    expect(out[0]).toBe(prev[0]);
    expect(out[1]).toBe(prev[1]);
    expect(out[2]).toBe(next[2]);
  });
  it('is the same list when nothing changed', () => {
    const prev = [item('a', 'one'), item('b', 'two')];
    expect(keepUnchanged(prev, [item('a', 'one'), item('b', 'two')])).toBe(prev);
  });
  it('takes the new object for a row that changed, or moved in time', () => {
    const prev = [item('a', 'one'), item('b', 'two')];
    const out = keepUnchanged(prev, [item('a', 'one!'), item('b', 'two', 2)]);
    expect(out[0]).not.toBe(prev[0]);
    expect(out[0].kind).toEqual({ t: 'assistantText', text: 'one!' });
    expect(out[1]).not.toBe(prev[1]);
  });
  it('says exactly what the new parse says, rows gone included', () => {
    const prev = [item('a', 'one'), item('b', 'two'), item('c', 'three')];
    const next = [item('c', 'three')];
    expect(keepUnchanged(prev, next)).toEqual(next);
    expect(keepUnchanged(prev, [])).toEqual([]);
  });
  it('compares parsed data by what it holds', () => {
    expect(equal({ a: [1, { b: 'x' }] }, { a: [1, { b: 'x' }] })).toBe(true);
    expect(equal({ a: 1 }, { a: 1, b: undefined })).toBe(false);
    expect(equal({ a: 1, b: undefined }, { a: 1, c: undefined })).toBe(false);
    expect(equal([1, 2], { 0: 1, 1: 2 })).toBe(false);
    expect(equal([1, 2], [1, 2, 3])).toBe(false);
    expect(equal(null, {})).toBe(false);
    expect(equal(NaN, NaN)).toBe(true);
    expect(equal('1', 1)).toBe(false);
  });
});

// ── ui/seen.ts, against a stand-in page ──

function page(o: { visible?: boolean; focused?: boolean } = {}) {
  const classes = new Set<string>();
  const on: Record<string, (() => void)[]> = {};
  let seenCb: ((seen: boolean) => void) | null = null;
  const doc = {
    visibilityState: o.visible === false ? 'hidden' : 'visible',
    hasFocus: () => win.focused,
    documentElement: { classList: { toggle: (c: string, f: boolean) => { if (f) classes.add(c); else classes.delete(c); } } },
    addEventListener: (k: string, f: () => void) => { (on[k] ??= []).push(f); },
  };
  const win = {
    focused: o.focused !== false,
    addEventListener: (k: string, f: () => void) => { (on['w:' + k] ??= []).push(f); },
    bromureElectron: { onWindowSeen: (cb: (s: boolean) => void) => { seenCb = cb; } },
  };
  vi.stubGlobal('document', doc);
  vi.stubGlobal('window', win);
  return {
    classes, doc, win,
    fire: (k: string) => on[k]?.forEach(f => f()),
    electronSays: (seen: boolean) => seenCb?.(seen),
  };
}
async function fresh() { vi.resetModules(); return import('../src/ui/seen'); }
afterEach(() => { vi.unstubAllGlobals(); vi.useRealTimers(); });

describe('whether anyone can see the window', () => {
  it('Electron says so for a hidden or minimised window', async () => {
    const p = page();
    const s = await fresh();
    expect(s.isSeen()).toBe(true);
    expect(p.classes.has('unseen')).toBe(false);
    const heard: boolean[] = [];
    s.onSeenChange(v => heard.push(v));
    p.electronSays(false);
    expect(s.isSeen()).toBe(false);
    expect(p.classes.has('unseen')).toBe(true);
    p.electronSays(true);
    expect(p.classes.has('unseen')).toBe(false);
    expect(heard).toEqual([false, true]);
  });
  it('and a hidden tab, through the page', async () => {
    const p = page({ visible: false });
    const s = await fresh();
    expect(s.isSeen()).toBe(false);
    p.doc.visibilityState = 'visible';
    p.fire('visibilitychange');
    expect(s.isSeen()).toBe(true);
  });
  it('a window not focused is marked so (the decorations rest), and back', async () => {
    const p = page({ focused: false });
    const s = await fresh();
    expect(p.classes.has('unfocused')).toBe(true);
    expect(s.isSeen()).toBe(true);                 // still seen: nothing else slows
    p.win.focused = true; p.fire('w:focus');
    expect(p.classes.has('unfocused')).toBe(false);
    p.win.focused = false; p.fire('w:blur');
    expect(p.classes.has('unfocused')).toBe(true);
  });
  it('a pause ends at once when the window comes back', async () => {
    vi.useFakeTimers();
    page();
    const s = await fresh();
    let done = false;
    s.seenDelay(400, 5000).done.then(() => { done = true; });
    await vi.advanceTimersByTimeAsync(399); expect(done).toBe(false);
    await vi.advanceTimersByTimeAsync(1); expect(done).toBe(true);
    s.setWindowSeen(false);
    done = false;
    s.seenDelay(400, 5000).done.then(() => { done = true; });
    await vi.advanceTimersByTimeAsync(4000); expect(done).toBe(false);
    s.setWindowSeen(true);
    await vi.advanceTimersByTimeAsync(0); expect(done).toBe(true);
    s.setWindowSeen(false);
    done = false;
    s.seenDelay(400, 5000).done.then(() => { done = true; });
    await vi.advanceTimersByTimeAsync(5000); expect(done).toBe(true);
  });
  it('a cancelled pause ends too (whoever waits on it can stop)', async () => {
    vi.useFakeTimers();
    page();
    const s = await fresh();
    for (const seen of [true, false]) {
      s.setWindowSeen(seen);
      let done = false;
      const w = s.seenDelay(400, 5000);
      w.done.then(() => { done = true; });
      w.cancel();
      await vi.advanceTimersByTimeAsync(0);
      expect(done).toBe(true);
    }
  });
});

// ── the motion budget (theme.css) ──

const css = (f: string) => fs.readFileSync(path.join(__dirname, '../src', f), 'utf8');
const DECORATIONS = [
  ['features/sidebar/sidebar.css', /\.agent-dot\.pulse \{ animation: [^;]*var\(--motion-pulse\)/],
  ['features/sidebar/sidebar.css', /animation: unread-turn 6s var\(--motion-orb\)/],
  ['features/sidebar/sidebar.css', /\.sb-vmicon-dot\.pulse \{ animation: [^;]*var\(--motion-blink\)/],
  ['features/stage/chat/subagents.css', /\.sa-ring \{ animation: [^;]*var\(--motion-ring\)/],
  ['features/stage/chat/subagents.css', /animation: sa-glimmer 1\.8s var\(--motion-glimmer\)/],
] as const;

describe('the endless decorations', () => {
  const theme = css('ui/theme.css');
  it('take their rates from the one motion budget', () => {
    for (const [file, re] of DECORATIONS) expect(css(file)).toMatch(re);
    for (const v of ['orb', 'pulse', 'ring', 'glimmer', 'blink']) expect(theme).toMatch(new RegExp(`--motion-${v}: steps\\(\\d+\\);`));
  });
  it('rest while the window isn\'t focused, and in reduced motion, at full size and opacity', () => {
    const rest = /:root\.unfocused \.agent-dot\.pulse, :root\.unfocused \.unread-mark::before, :root\.unfocused \.sa-ring,\s*:root\.unfocused \.sb-vmicon-dot\.pulse, :root\.unfocused \.chat-caret \{ animation: none !important; \}/;
    expect(theme).toMatch(rest);
    expect(theme).toMatch(/:root\.unfocused \.sa-glimmer > \.sa-shine \{ display: none !important; \}/);
    const reduced = theme.slice(theme.indexOf('@media (prefers-reduced-motion: reduce)'));
    expect(reduced).toMatch(/\.agent-dot\.pulse, \.unread-mark::before, \.sa-ring, \.sb-vmicon-dot\.pulse, \.chat-caret \{ animation: none !important; \}/);
    // "none", not "paused": the dot is back at its own size and opacity.
    expect(css('features/sidebar/sidebar.css')).toMatch(/\.agent-dot \{[^}]*\}/);
    expect(css('features/sidebar/sidebar.css')).not.toMatch(/\.agent-dot \{[^}]*(opacity|scale)/);
  });
  it('everything holds still while no one can see the window', () => {
    expect(theme).toMatch(/:root\.unseen \*, :root\.unseen \*::before, :root\.unseen \*::after \{ animation-play-state: paused !important; \}/);
  });
});

// ── the archive, sorted once per change ──

describe('the archive', () => {
  it('is the archived ones, the latest first; ties keep their order; undated last', () => {
    const s = (id: string, archivedAt?: string, more: object = {}) => ({ id, profileID: 'w', title: id, tool: 'claude', archivedAt, ...more }) as any;
    const list = [
      s('a', '2026-12-01T10:00:00Z'), s('live'), s('b', '2026-12-03T10:00:00Z'), s('c', '2026-12-01T10:00:00Z'),
      s('gone', '2026-12-05T10:00:00Z', { deletedAt: '2026-12-06T10:00:00Z' }), s('sb', '2026-12-04T10:00:00Z', { role: 'switchboard' }),
      s('d', '2026-12-02T10:00:00.500Z'), s('bad', 'not a date'),
    ];
    expect(archivedSessions(list).map(x => x.id)).toEqual(['b', 'd', 'a', 'c', 'bad']);
  });
});
