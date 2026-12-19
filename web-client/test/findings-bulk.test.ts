import { describe, it, expect } from 'vitest';
import { handable, triage, Tally, range, selectionAfterChange, ticksShown, tickAllState, gate, partialText, FLAGGED_WHY } from '../src/features/boards/findingsBulk';

// The Findings table's ticks and bulk bar (AutomationHubView.swift FindingBulk,
// FindingsList.range, HubFindingsTab.selectionAfterChange).
const f = (id: string, status: string, extra: any = {}) => ({ id, status, ...extra });

describe('Findings bulk bar', () => {
  it('hands over only open findings without a fix', () => {
    expect(handable([f('a', 'new'), f('b', 'triaged', { taskID: 't' }), f('c', 'fixed'), f('d', 'inProgress')]).map(x => x.id)).toEqual(['a', 'd']);
  });
  it('offers the triage verbs that apply', () => {
    expect(triage([f('a', 'new'), f('b', 'triaged'), f('c', 'dismissed')])).toEqual({ backlog: ['a'], close: ['a', 'b'], reopen: ['c'] });
  });
  it('counts replies and keeps the first failure', () => {
    const t = new Tally(3);
    t.add({ kind: 'done' }); t.add({ kind: 'flagged' }); expect(t.finished).toBe(false);
    t.add({ kind: 'failed', why: 'x' });
    expect(t.finished).toBe(true); expect(t.sent).toBe(1); expect(t.firstFailure).toBe(FLAGGED_WHY);
    expect(partialText(t.sent, t.total, t.firstFailure!)).toBe(`1 of 3 went; the others didn't: ${FLAGGED_WHY}`);
  });
  it('sends the flagged ones confirmed, or leaves them out', () => {
    const fl = new Set(['b']);
    expect(gate(['a', 'b'], fl, true)).toEqual({ send: ['a', 'b'], confirmed: fl });
    expect(gate(['a', 'b'], fl, false).send).toEqual(['a']);
  });
});

describe('Findings ticks', () => {
  const rows = ['a', 'b', 'c', 'd'];
  it('⇧-click ticks the range either way', () => {
    expect(range('b', 'd', rows)).toEqual(['b', 'c', 'd']);
    expect(range('d', 'b', rows)).toEqual(['b', 'c', 'd']);
    expect(range('z', 'c', rows)).toEqual(['c']);
  });
  it('keeps ticks only on rows shown', () => {
    expect([...ticksShown(new Set(['a', 'x']), rows)]).toEqual(['a']);
  });
  it('tick-all glyph: none, some, all', () => {
    expect(tickAllState(new Set(), rows)).toBe('none');
    expect(tickAllState(new Set(['a']), rows)).toBe('some');
    expect(tickAllState(new Set(rows), rows)).toBe('all');
    expect(tickAllState(new Set(), [])).toBe('none');
  });
});

describe('Selection after the rows change', () => {
  it('drops a finding that left the rows', () => expect(selectionAfterChange('a', ['a', 'b'], ['b'])).toBeNull());
  it('keeps one not among the rows yet (a jump ahead of the mirror)', () => expect(selectionAfterChange('z', ['a'], ['b'])).toBe('z'));
  it('keeps one still shown', () => expect(selectionAfterChange('b', ['a', 'b'], ['b'])).toBe('b'));
});
