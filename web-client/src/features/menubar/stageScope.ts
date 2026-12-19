// What the menu bar's machine items act on, with this window in front — the
// port of RemoteHostWindow.stageScope / tabInView / workspaceOnStage
// (FatClientController.swift, "Menu bar, with this window in front") and of
// toggleLinux's routing. Pure: no React, so the rules can be tested.

import type { StageSelection } from '../../app/hostContext';
import type { AgentSession, RemoteState, VMTab } from '../../core/remote/types';
import { buildListModel, hasEnded, isLaunching, liveTab, type ListModel } from '../sidebar/model';

export interface StageScope {
  /** The workspace in view: what New Tab, ⇧⌘I and the tab actions mean. */
  workspace?: string;
  /** Whether that workspace's tabs are on stage. A resting or launching
   *  session shows an overlay — no terminal, no chat on its tab — so the
   *  worktree items have no tab to act on. */
  tabsOnStage: boolean;
  /** The tab on stage, by its own index (a mounted terminal, or the window a
   *  mounted chat is for); undefined with nothing on stage. */
  displayed?: number;
}

/** A session whose chat or terminal is mounted live (Stage.chatModeFor 'live'). */
function sessionIsLive(s: AgentSession, m: ListModel): boolean {
  return !hasEnded(s) && !isLaunching(s) && !!liveTab(s, m);
}

/** `stageScope`: a session selected means its own machine, whose tabs are on
 *  stage only once it is live; a machine's terminal or dashboard means that
 *  machine. Anything else (home, rooms, boards…) has no workspace in view. */
export function stageScope(sel: StageSelection, st: RemoteState | null | undefined, m: ListModel = buildListModel(st)): StageScope {
  if (!st) return { tabsOnStage: false };
  if (sel.kind === 'session') {
    const s = st.agentSessions?.find(x => x.id === sel.sessionID);
    if (!s?.profileID) return { tabsOnStage: false };
    const live = sessionIsLive(s, m);
    return { workspace: s.profileID, tabsOnStage: live, displayed: live ? s.windowIndex ?? undefined : undefined };
  }
  if (sel.kind === 'workspace') return { workspace: sel.workspaceID, tabsOnStage: true, displayed: sel.windowIndex };
  return { tabsOnStage: false };
}

/** `tabInView`'s choice: the tab on stage, resolved by its own index — gone
 *  from the roster means no tab (the items disable), never the active one;
 *  with nothing on stage, the workspace's active tab. */
export function pickTabInView<T extends { index: number; active?: boolean }>(tabs: readonly T[], displayed: number | undefined): T | undefined {
  if (displayed != null) return tabs.find(t => t.index === displayed);
  return tabs.find(t => t.active);
}

export function tabInView(scope: StageScope, st: RemoteState | null | undefined): (VMTab & Record<string, any>) | undefined {
  if (!scope.workspace || !scope.tabsOnStage) return undefined;
  const tabs = (st?.vms?.find(v => v.id === scope.workspace)?.tabs ?? []) as (VMTab & Record<string, any>)[];
  return pickTabInView(tabs, scope.displayed);
}

/** `workspaceOnStage`: the workspace Delete means — shown (its terminal or
 *  dashboard), not merely a session's machine. */
export function workspaceOnStage(sel: StageSelection): string | undefined {
  return sel.kind === 'workspace' ? sel.workspaceID : undefined;
}

/** Worktree items' enablement (validateForRemote). */
export function tabActionsEnabled(tab: (VMTab & Record<string, any>) | undefined) {
  const isWorktree = !!tab?.worktreeBranch;
  return { newWorktree: !!tab && !!(tab.isGitRepo || tab.repoRoot || isWorktree), worktree: isWorktree };
}

/** What ⌥⌘U does (RemoteHostWindow.toggleLinux). */
export type ToggleLinux =
  | { kind: 'view'; mode: 'chat' | 'terminal' }                       // the session's own chat / terminal
  | { kind: 'select'; selection: StageSelection; terminal?: boolean }  // somewhere else
  | { kind: 'none' };

export function toggleLinux(sel: StageSelection, st: RemoteState | null | undefined, viewMode: 'chat' | 'terminal',
                            m: ListModel = buildListModel(st)): ToggleLinux {
  if (!st) return { kind: 'none' };
  if (sel.kind === 'session') {
    const s = st.agentSessions?.find(x => x.id === sel.sessionID);
    if (!s) return { kind: 'none' };
    const live = sessionIsLive(s, m);
    if (viewMode === 'terminal' && live) return { kind: 'view', mode: 'chat' };
    const running = st.workspaces?.find(w => w.id === s.profileID)?.state;
    if (live && s.windowIndex != null && (running === 'running' || running === 'booting' || running == null)) return { kind: 'view', mode: 'terminal' };
    // showLinux(for:): the machine's tab for the session, else its dashboard.
    if (s.windowIndex != null && liveTab(s, m)) {
      return { kind: 'select', selection: { kind: 'workspace', workspaceID: s.profileID, windowIndex: s.windowIndex }, terminal: true };
    }
    if (st.workspaces?.some(w => w.id === s.profileID)) return { kind: 'select', selection: { kind: 'workspace', workspaceID: s.profileID } };
    return { kind: 'none' };
  }
  // sessionOnShownTab: the session hosted by the terminal tab on stage.
  if (sel.kind === 'workspace' && sel.windowIndex != null) {
    const s = st.agentSessions?.find(x => x.profileID === sel.workspaceID && x.windowIndex === sel.windowIndex && !hasEnded(x));
    if (s) return { kind: 'select', selection: { kind: 'session', sessionID: s.id } };
  }
  return { kind: 'none' };
}

/** What the user has on stage, as far as a late New Tab cares (StageSnapshot). */
export function stageSnapshot(sel: StageSelection): string {
  return JSON.stringify(sel);
}

/** A new tab's index: the highest one not in `before` (showNewestTab). */
export function freshTab(before: ReadonlySet<number>, tabs: readonly { index: number }[]): number | undefined {
  const fresh = tabs.map(t => t.index).filter(i => !before.has(i));
  return fresh.length ? Math.max(...fresh) : undefined;
}
