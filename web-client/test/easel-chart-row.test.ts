import { describe, it, expect } from 'vitest';
import { displayRequest, isActivity } from '../src/features/stage/chat/rows';
import type { TranscriptItem } from '../src/features/stage/transcript/types';

// Claude Code's mcp__easel__chart draws only in Claude's terminal (its result
// is text), so the web chat folded the call into the activity row and the
// chart vanished. A call with inline data now gets a card of its own.

const call = (input: unknown, name = 'mcp__easel__chart') =>
  ({ id: 'u1', kind: { t: 'toolUse', name, summary: '', detail: JSON.stringify(input) } }) as unknown as TranscriptItem;

describe('easel chart calls in the web chat', () => {
  it('shows a call with inline records as a card, not folded activity', () => {
    const input = { data: [{ kind: 'fix', n: 3 }, { kind: 'feat', n: 1 }], x: 'kind', y: ['n'], form: 'bars', combine: 'sum', title: 'Commits' };
    const item = call(input);
    expect(isActivity(item)).toBe(false);
    expect(displayRequest('mcp__easel__chart', JSON.stringify(input))).toMatchObject({ kind: 'easel', title: 'Commits', form: 'bars' });
  });

  it('shows a call with a text table', () => {
    const r = displayRequest('mcp__easel__chart', JSON.stringify({ data: 'day,n\nmon,3\ntue,5\n' }));
    expect(r).toEqual({ kind: 'easel', data: 'day,n\nmon,3\ntue,5', title: undefined, form: undefined });
  });

  it('leaves a call without inline data as a tool row, as on the Mac', () => {
    expect(isActivity(call({ x: 'day', y: ['n'] }))).toBe(true);
    expect(isActivity(call({ data: '   ' }))).toBe(true);
    expect(isActivity(call({ data: [] }))).toBe(true);
    expect(isActivity(call({ data: 'r3' }))).toBe(true);
    expect(isActivity(call({ data: 'name,n' }))).toBe(true);
    expect(isActivity(call({ data: [1, 2] }))).toBe(true);
  });

  it('takes the tool under any server prefix, as the Mac does', () => {
    const input = { data: 'a,b\n1,2' };
    for (const n of ['easel__chart', 'mcp__plugin_x__easel__chart', 'easel.chart', 'mod.easel.chart'])
      expect(isActivity(call(input, n))).toBe(false);
  });

  it("doesn't take other servers' chart tools", () => {
    expect(displayRequest('mcp__other__chart', JSON.stringify({ data: 'a,b\n1,2' }))).toBeNull();
  });
});
