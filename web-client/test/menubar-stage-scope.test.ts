import { describe, it, expect } from 'vitest';
import { freshTab, pickTabInView, stageScope, tabActionsEnabled, tabInView, toggleLinux, workspaceOnStage } from '../src/features/menubar/stageScope';
import type { RemoteState } from '../src/core/remote/types';

const A = 'ws-a', B = 'ws-b';
function state(over: Partial<RemoteState> = {}): RemoteState {
  return {
    version: 1,
    workspaces: [{ id: A, name: 'Alpha', color: 'blue', tool: 'claude', state: 'running' }, { id: B, name: 'Beta', color: 'red', tool: 'claude', state: 'running' }],
    vms: [
      { id: A, tabs: [{ index: 0, title: 'shell', active: true, isGitRepo: true }, { index: 2, title: 'wt', worktreeBranch: 'feat' }] },
      { id: B, tabs: [{ index: 1, title: 'b', active: true }] },
    ] as any,
    agentSessions: [
      { id: 'live', profileID: A, windowIndex: 2, title: 'Live' },
      { id: 'resting', profileID: B, title: 'Resting', endedAt: '2026-12-01T00:00:00Z' },
      { id: 'launching', profileID: A, windowIndex: 0, launchingSince: '2026-12-01T00:00:00Z', title: 'Launching' },
      { id: 'gone', profileID: A, windowIndex: 9, title: 'Gone' },
    ] as any,
    ...over,
  };
}

describe('menu bar stage scope (RemoteHostWindow.stageScope / tabInView)', () => {
  it("a live session means its own machine and its own tab, by index", () => {
    const st = state();
    const sc = stageScope({ kind: 'session', sessionID: 'live' }, st);
    expect(sc).toEqual({ workspace: A, tabsOnStage: true, displayed: 2 });
    expect(tabInView(sc, st)?.index).toBe(2);
    expect(tabActionsEnabled(tabInView(sc, st))).toEqual({ newWorktree: true, worktree: true });
  });
  it('a resting or launching session has a workspace in view but no tabs on stage', () => {
    const st = state();
    for (const id of ['resting', 'launching']) {
      const sc = stageScope({ kind: 'session', sessionID: id }, st);
      expect(sc.workspace).toBeDefined();
      expect(sc.tabsOnStage).toBe(false);
      expect(tabInView(sc, st)).toBeUndefined();
      expect(tabActionsEnabled(tabInView(sc, st))).toEqual({ newWorktree: false, worktree: false });
    }
  });
  it('a shown tab gone from the roster is no tab, never the active one', () => {
    expect(pickTabInView([{ index: 0, active: true }], 5)).toBeUndefined();
    const st = state();
    const sc = stageScope({ kind: 'workspace', workspaceID: A, windowIndex: 7 }, st);
    expect(tabInView(sc, st)).toBeUndefined();
  });
  it("nothing on stage: the workspace's active tab", () => {
    const st = state();
    const sc = stageScope({ kind: 'workspace', workspaceID: A }, st);
    expect(tabInView(sc, st)?.index).toBe(0);
    expect(tabActionsEnabled(tabInView(sc, st))).toEqual({ newWorktree: true, worktree: false });
  });
  it('home, rooms and boards have no workspace in view', () => {
    expect(stageScope({ kind: 'home' }, state()).workspace).toBeUndefined();
    expect(stageScope({ kind: 'task-board' }, state()).workspace).toBeUndefined();
  });
  it('Delete means a shown workspace only', () => {
    expect(workspaceOnStage({ kind: 'workspace', workspaceID: A })).toBe(A);
    expect(workspaceOnStage({ kind: 'session', sessionID: 'live' })).toBeUndefined();
  });
  it("a late New Tab takes the newest index the roster didn't have", () => {
    expect(freshTab(new Set([0, 2]), [{ index: 0 }, { index: 2 }])).toBeUndefined();
    expect(freshTab(new Set([0, 2]), [{ index: 0 }, { index: 2 }, { index: 3 }, { index: 4 }])).toBe(4);
  });
});

describe('⌥⌘U (RemoteHostWindow.toggleLinux)', () => {
  it("flips a live session between its chat and its terminal", () => {
    const st = state();
    expect(toggleLinux({ kind: 'session', sessionID: 'live' }, st, 'chat')).toEqual({ kind: 'view', mode: 'terminal' });
    expect(toggleLinux({ kind: 'session', sessionID: 'live' }, st, 'terminal')).toEqual({ kind: 'view', mode: 'chat' });
  });
  it("a session that isn't live shows its machine (its tab, else its dashboard)", () => {
    const st = state();
    expect(toggleLinux({ kind: 'session', sessionID: 'launching' }, st, 'chat'))
      .toEqual({ kind: 'select', selection: { kind: 'workspace', workspaceID: A, windowIndex: 0 }, terminal: true });
    expect(toggleLinux({ kind: 'session', sessionID: 'resting' }, st, 'chat'))
      .toEqual({ kind: 'select', selection: { kind: 'workspace', workspaceID: B } });
  });
  it("from a machine's terminal, the session that tab hosts", () => {
    expect(toggleLinux({ kind: 'workspace', workspaceID: A, windowIndex: 2 }, state(), 'chat'))
      .toEqual({ kind: 'select', selection: { kind: 'session', sessionID: 'live' } });
    expect(toggleLinux({ kind: 'workspace', workspaceID: B, windowIndex: 1 }, state(), 'chat')).toEqual({ kind: 'none' });
  });
});
