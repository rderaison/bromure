import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FileExplorerModel } from '../src/features/machines/fileModel';

// The Files pane lists before it asks git (FileListingTests.swift).
const b64 = (s: string) => Buffer.from(s).toString('base64');
const LIST = b64('/r\x03\x02/r\x01fa.txt\0dsub\0\x03/r\n');
const never = () => new Promise<string>(() => {});

function setup(list: (n: number) => Promise<string>, status: () => Promise<string>) {
  const calls = { list: 0, status: 0, priorities: [] as number[] };
  const g = { list, status };
  const host = { guestExec: (_: string, cmd: string, _t: number, priority: number) => {
    if (cmd.includes('status --porcelain')) { calls.status++; return g.status(); }
    calls.list++; calls.priorities.push(priority);
    return g.list(calls.list);
  } };
  const m = new FileExplorerModel(host as any);
  m.setLocation('w', '/r', null);
  return { m, calls, g };
}

describe('the Files pane', () => {
  beforeEach(() => { vi.useFakeTimers(); });
  afterEach(() => { vi.useRealTimers(); });

  it('shows the files while git status is still out', async () => {
    const { m, calls } = setup(async () => LIST, never);
    await vi.advanceTimersByTimeAsync(0);
    expect(m.rootNodes.map(n => n.name).sort()).toEqual(['a.txt', 'sub']);
    expect(m.loading).toBe(false);
    expect(calls.priorities).toEqual([2]);
  });

  it('keeps the marks over one lost status, not over two', async () => {
    const { m, g } = setup(async () => LIST, async () => b64('\x02/r\x01 M a.txt\0'));
    await vi.advanceTimersByTimeAsync(0);
    expect(m.statuses.has('a.txt')).toBe(true);
    g.status = () => Promise.reject(new Error('busy'));
    await m.refresh();
    expect(m.statuses.has('a.txt') && !m.statusFailed).toBe(true);
    await m.refresh();
    expect(m.statuses.size === 0 && m.statusFailed).toBe(true);
    expect(m.loadError).toBe(null);
  });

  it('asks again when the listing fails or stays unanswered', async () => {
    const failed = setup(n => (n === 1 ? Promise.reject(new Error('gone')) : Promise.resolve(LIST)), never);
    await vi.advanceTimersByTimeAsync(0);
    expect(failed.m.rootNodes.length).toBe(2);
    const silent = setup(n => (n === 1 ? never() : Promise.resolve(LIST)), never);
    await vi.advanceTimersByTimeAsync(5900);
    expect(silent.m.loading).toBe(true);
    await vi.advanceTimersByTimeAsync(200);
    expect(silent.m.rootNodes.length).toBe(2);
    const dead = setup(() => Promise.reject(new Error('gone')), never);
    await vi.advanceTimersByTimeAsync(0);
    expect(dead.m.loadError).toBe('gone');
    expect(dead.calls.list).toBe(2);
  });
});
