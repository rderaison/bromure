import { describe, it, expect } from 'vitest';
import { buildListModel, byTitle, distinctTitle, rowWindow, rowsHeight } from '../src/features/sidebar/model';

// Thousands of archived sessions: each row finds its namesakes in an index
// instead of searching every session (SidebarScaleTests.swift).
const ws = [{ id: 'w1', name: 'Platform' }, { id: 'w2', name: 'Payments' }] as any[];
const m = buildListModel({ workspaces: ws, vms: [], agentSessions: [] } as any);
const sessions = Array.from({ length: 2500 }, (_, i) => ({
  id: 's' + i, title: 'Task ' + (i % 900), profileID: i % 3 ? 'w1' : 'w2', tool: 'claude',
  cwd: i % 5 ? '/home/ubuntu/proj' + (i % 7) : '/home/ubuntu', nickname: i % 11 ? undefined : 'n' + i,
  createdAt: new Date(Date.UTC(2026, 0, 1) + i * 60000).toISOString(), archivedAt: '2026-02-01T00:00:00Z',
  deletedAt: i % 13 ? undefined : '2026-02-02T00:00:00Z',
})) as any[];

describe('sidebar at scale', () => {
  it('namesakes from the index name rows as a search of every session does', () => {
    const titled = byTitle(sessions);
    for (const s of sessions) expect(distinctTitle(s, titled.get(s.title) ?? [], m)).toBe(distinctTitle(s, sessions, m));
  });
  it('a title nobody shares stays bare', () => {
    const one = [...sessions, { ...sessions[0], id: 'solo', title: 'Only me' }];
    expect(distinctTitle(one[one.length - 1], byTitle(one).get('Only me') ?? [], m)).toBe('Only me');
  });
});

describe('lazy rows window', () => {
  it('the stack is exactly the rows and their 1 pt gaps', () => {
    expect(rowsHeight(0)).toBe(0);
    expect(rowsHeight(1)).toBe(48);
    expect(rowsHeight(2500)).toBe(2500 * 49 - 1);
  });
  it('builds the rows on screen and 8 each side', () => {
    expect(rowWindow(2500, 0, 800)).toEqual([0, 17 + 8]);             // ceil(800/49) = 17
    expect(rowWindow(2500, -49 * 1000, 800)).toEqual([992, 1017 + 8]);
  });
  it('a stack below the fold builds only its overscan', () => {
    expect(rowWindow(2500, 2000, 800)).toEqual([0, 0]);
    expect(rowWindow(2500, 700, 800)).toEqual([0, 3 + 8]);
  });
  it('scrolled past the stack: none, and never past its end', () => {
    expect(rowWindow(100, -49 * 200, 800)).toEqual([100, 100]);
    expect(rowWindow(100, -49 * 95, 800)).toEqual([87, 100]);
  });
});
