// The Checking step (TaskCheck.swift, TaskCheckLine in CodingKanbanView.swift):
// a second agent looks at a finished task before the user is asked to review
// it. The card stays in Review meanwhile; `check` says where it stands.
//
// Wire: CodingTask.check {phase, checker, startedAt, endedAt?, sentBack,
// summary?}, CodingTask.checkWork (true / false / absent = the workspace's
// choice), ReviewComment.fromCheck. POST /tasks/<id>/check {run: true|false};
// a refusal is {ok: false, error}. A host from before has no such route: it
// answers {error: "unknown action"}, and never sends `check`.

import type { CodingTask } from './model';
import { toolName, isNoCode, isLocating } from './model';

export type CheckPhase = 'running' | 'passed' | 'failed' | 'unfinished';
export interface TaskCheck {
  phase: CheckPhase; checker: string; startedAt?: string; endedAt?: string;
  sentBack?: number; summary?: string;
}

const PHASES: readonly string[] = ['running', 'passed', 'failed', 'unfinished'];

/** The task's check as this client knows it. A phase it doesn't know (a
 *  newer host's) is no check at all here: the card shows what it would
 *  without one, never something wrong. */
export function checkOf(t: CodingTask): TaskCheck | null {
  const c = t.check as any;
  if (!c || !PHASES.includes(c.phase)) return null;
  return {
    phase: c.phase, checker: typeof c.checker === 'string' ? c.checker : '',
    startedAt: c.startedAt, endedAt: c.endedAt,
    sentBack: typeof c.sentBack === 'number' ? c.sentBack : 0,
    summary: typeof c.summary === 'string' ? c.summary : undefined,
  };
}

/** TaskCheck.checkerName: the agent's name, else its raw value. */
export const checkerName = (c: TaskCheck) => c.checker ? toolName(c.checker) : 'An agent';

/** TaskCheckLine.text. */
export function checkText(c: TaskCheck): string {
  switch (c.phase) {
    case 'running': return `${checkerName(c)} is checking the work…`;
    case 'passed': return `Checked by ${checkerName(c)}`;
    case 'failed': return `${checkerName(c)} found problems`;
    case 'unfinished': return 'Not checked';
  }
}

/** In Review, a second agent still at it (CodingTask.isBeingChecked). */
export const isBeingChecked = (t: CodingTask) => t.stage === 'testing' && checkOf(t)?.phase === 'running';

/** The Review card menu's check item (CodingKanbanView's reviewMenu), or
 *  null where there's none: being landed, no code, the worktree still being
 *  looked for, or a host known not to check. `run`: the body's `run`. */
export function checkMenuItem(t: CodingTask, hostChecks: boolean): { label: string; run: boolean } | null {
  if (!hostChecks || t.stage !== 'testing' || t.landing || isNoCode(t) || isLocating(t)) return null;
  if (isBeingChecked(t)) return { label: 'Skip the Check', run: false };
  return { label: t.check == null ? 'Check the Work' : 'Check Again', run: true };
}

/** What POST /tasks/<id>/check answered: done, refused (and why), or a host
 *  without the route. */
export type CheckAnswer = { kind: 'ok' } | { kind: 'refused'; why: string } | { kind: 'unsupported' };
export function checkAnswer(r: any): CheckAnswer {
  if (r && typeof r === 'object') {
    if (r.ok === false) return { kind: 'refused', why: typeof r.error === 'string' ? r.error : '' };
    if (typeof r.error === 'string') return /^unknown action/.test(r.error) ? { kind: 'unsupported' } : { kind: 'refused', why: r.error };
  }
  return { kind: 'ok' };
}

/** Whether the host can check tasks: a host that can says, for each
 *  workspace in /state, whether its finished tasks are checked (`taskCheck`,
 *  resolved). A host from before sends none: no menu items, no picker. */
export const stateChecks = (st: { workspaces?: readonly unknown[] } | null | undefined) =>
  Array.isArray(st?.workspaces) && st.workspaces.some(w => typeof (w as any)?.taskCheck === 'boolean');

// Hosts that answered "unknown action" all the same: their menus lose the
// items for the page's life.
const without = new WeakSet<object>();
export const hostChecks = (host: object, st: Parameters<typeof stateChecks>[0]) => stateChecks(st) && !without.has(host);
export const hostLacksChecks = (host: object) => { without.add(host); };

/** TaskChecking.label. */
export const onOff = (on: boolean) => on ? 'On' : 'Off';
/** TaskChecking.explanation. */
export const CHECK_EXPLANATION = "Before a finished task is yours to review, a second agent runs the project's tests and reads the change. What it finds goes back to the first agent, twice at most. It uses another agent than the one that did the work when the workspace has one. This uses more of your plan or API credit.";
export const CHECK_UNSUPPORTED = 'This server can’t check tasks: it needs a newer version of Bromure.';

/** TaskChecking.resolve: the task's choice, else its workspace's, else the app's. */
export const resolveCheck = (task: boolean | undefined, workspace: boolean | undefined, app: boolean) =>
  task ?? workspace ?? app;

/** "Workspace default (On)": the row's resolved choice; no parenthesis when
 *  the host doesn't say. */
export const workspaceDefaultLabel = (on: boolean | undefined) => `Workspace default${on == null ? '' : ` (${onOff(on)})`}`;

/** A stored choice as the Mac's `Bool?`: anything but a boolean is "no choice". */
export const choiceOf = (v: unknown): boolean | undefined => typeof v === 'boolean' ? v : undefined;
