import { describe, it, expect, vi } from 'vitest';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  checkOf, checkText, checkerName, isBeingChecked, checkMenuItem, checkAnswer, hostChecks, hostLacksChecks,
  resolveCheck, choiceOf, onOff, CHECK_UNSUPPORTED, stateChecks, workspaceDefaultLabel,
} from '../src/features/boards/check';
import { runCheck } from '../src/features/boards/checkActions';
import { CheckLine } from '../src/features/boards/CheckLine';
import { rebaseDraft, finishOf, type CodingTask } from '../src/features/boards/model';
import { withoutAppDefaults } from '../src/features/editor/model';

// The Checking step, as TaskCheck.swift / TaskCheckLine / the Review card
// menu in CodingKanbanView.swift (09b2d21ad) have it.

const task = (over: Partial<CodingTask> = {}): CodingTask => ({
  id: 'T1', title: 'Add CSV export', details: '', stage: 'testing', profileID: 'W1', repoPath: '~', tool: 'claude',
  comments: [], createdAt: '2026-12-28T00:00:00Z', branch: 'wt/csv', branchSlug: 'csv', worktreeDir: '/w', codeChanges: 3,
  ...over,
} as CodingTask);
const ST = { workspaces: [{ id: 'W1', taskCheck: false }] };
const check = (phase: string, extra: any = {}) => ({ phase, runID: 'R', checker: 'codex', startedAt: '2026-12-28T00:00:00Z', sentBack: 0, ...extra });

describe('the check line', () => {
  it('says each phase with the checker’s name, as the Mac', () => {
    expect(checkText(checkOf(task({ check: check('running') }))!)).toBe('Codex is checking the work…');
    expect(checkText(checkOf(task({ check: check('passed', { checker: 'kimi' }) }))!)).toBe('Checked by Kimi Code');
    expect(checkText(checkOf(task({ check: check('failed') }))!)).toBe('Codex found problems');
    expect(checkText(checkOf(task({ check: check('unfinished') }))!)).toBe('Not checked');
  });
  it('names an agent this client doesn’t know by its raw value', () => {
    expect(checkerName(checkOf(task({ check: check('passed', { checker: 'zed' }) }))!)).toBe('zed');
    expect(checkText(checkOf(task({ check: check('running', { checker: '' }) }))!)).toBe('An agent is checking the work…');
  });
  it('treats an unknown phase, or a check that isn’t one, as no check: the card keeps its usual line', () => {
    expect(checkOf(task({ check: check('reviewing') }))).toBeNull();
    expect(checkOf(task({ check: 'passed' }))).toBeNull();
    expect(checkOf(task({ check: null }))).toBeNull();
    expect(checkOf(task())).toBeNull();
    expect(isBeingChecked(task({ check: check('reviewing') }))).toBe(false);
  });
  it('shows the summary only in the review, and always as the tooltip', () => {
    const c = checkOf(task({ check: check('failed', { summary: 'The iPad layout breaks.' }) }))!;
    const card = renderToStaticMarkup(React.createElement(CheckLine, { check: c }));
    const review = renderToStaticMarkup(React.createElement(CheckLine, { check: c, detailed: true }));
    expect(card).toContain('Codex found problems');
    expect(card).not.toContain('bd-checkline-summary');
    expect(card).toContain('title="The iPad layout breaks."');
    expect(review).toContain('bd-checkline-summary');
    expect(review).toContain('The iPad layout breaks.');
  });
});

describe('the Review card menu', () => {
  it('offers Check the Work, Check Again or Skip the Check, with the body the route takes', () => {
    expect(checkMenuItem(task(), true)).toEqual({ label: 'Check the Work', run: true });
    expect(checkMenuItem(task({ check: check('passed') }), true)).toEqual({ label: 'Check Again', run: true });
    expect(checkMenuItem(task({ check: check('unfinished') }), true)).toEqual({ label: 'Check Again', run: true });
    expect(checkMenuItem(task({ check: check('running') }), true)).toEqual({ label: 'Skip the Check', run: false });
  });
  it('a check of a phase it doesn’t know is still a check: Check Again', () => {
    expect(checkMenuItem(task({ check: check('reviewing') }), true)).toEqual({ label: 'Check Again', run: true });
  });
  it('has none while landing, with no code, while the worktree is looked for, outside Review, or on a host without checks', () => {
    expect(checkMenuItem(task({ landing: { mode: 'merge', target: 'main', phase: 'needsYou' } }), true)).toBeNull();
    expect(checkMenuItem(task({ codeChanges: 0 }), true)).toBeNull();
    expect(checkMenuItem(task({ delegationID: 'D', worktreeDir: undefined, locatingSince: new Date().toISOString() }), true)).toBeNull();
    expect(checkMenuItem(task({ stage: 'inProgress' }), true)).toBeNull();
    expect(checkMenuItem(task(), false)).toBeNull();
  });
});

describe('POST /tasks/<id>/check', () => {
  const host = (answer: unknown) => {
    const h: any = { request: vi.fn(async () => { if (answer instanceof Error) throw answer; return answer; }), refreshSoon: vi.fn() };
    return h;
  };
  it('reads a refusal, an older host and a success apart', () => {
    expect(checkAnswer({ ok: true })).toEqual({ kind: 'ok' });
    expect(checkAnswer({ ok: false, error: 'It’s being checked already.' })).toEqual({ kind: 'refused', why: 'It’s being checked already.' });
    expect(checkAnswer({ error: 'unknown action', action: 'check' })).toEqual({ kind: 'unsupported' });
    expect(checkAnswer({ ok: false })).toEqual({ kind: 'refused', why: '' });
    expect(checkAnswer({ ok: false, error: 'unknown action in the guest' })).toEqual({ kind: 'refused', why: 'unknown action in the guest' });
    expect(checkAnswer({ error: 'no handler' })).toEqual({ kind: 'refused', why: 'no handler' });
  });
  it('sends {run} and says the refusal', async () => {
    const h = host({ ok: false, error: 'Only a task in Review can be checked.' }), say = vi.fn();
    await runCheck(h, 'T/1', true, say);
    expect(h.request).toHaveBeenCalledWith('POST', '/tasks/T%2F1/check', { run: true }, { allowError: true });
    expect(say).toHaveBeenCalledWith(expect.objectContaining({ title: 'The work wasn’t checked', message: 'Only a task in Review can be checked.' }));
    expect(h.refreshSoon).toHaveBeenCalled();
    expect(hostChecks(h, ST)).toBe(true);
  });
  it('says nothing when it worked; Skip sends run: false', async () => {
    const h = host({ ok: true }), say = vi.fn();
    await runCheck(h, 'T1', false, say);
    expect(h.request).toHaveBeenCalledWith('POST', '/tasks/T1/check', { run: false }, { allowError: true });
    expect(say).not.toHaveBeenCalled();
  });
  it('an older host: said once, and its menus lose the items', async () => {
    const h = host({ error: 'unknown action', action: 'check' }), say = vi.fn();
    expect(hostChecks(h, ST)).toBe(true);
    await runCheck(h, 'T1', true, say);
    expect(say).toHaveBeenCalledWith(expect.objectContaining({ message: CHECK_UNSUPPORTED }));
    expect(hostChecks(h, ST)).toBe(false);
    expect(checkMenuItem(task(), hostChecks(h, ST))).toBeNull();
    // Another host is not affected.
    expect(hostChecks(host({}), ST)).toBe(true);
  });
  it('a transport failure is said too', async () => {
    const h = host(new Error('connection lost')), say = vi.fn();
    await runCheck(h, 'T1', false, say);
    expect(say).toHaveBeenCalledWith(expect.objectContaining({ title: 'The check wasn’t skipped', message: 'connection lost' }));
    expect(hostChecks(h, ST)).toBe(true);
    hostLacksChecks(h);
    expect(hostChecks(h, ST)).toBe(false);
  });
});

describe('Check finished tasks', () => {
  it('resolves the task’s choice, else the workspace’s, else the app’s', () => {
    expect(resolveCheck(undefined, undefined, false)).toBe(false);
    expect(resolveCheck(undefined, undefined, true)).toBe(true);
    expect(resolveCheck(undefined, false, true)).toBe(false);
    expect(resolveCheck(true, false, false)).toBe(true);
    expect(resolveCheck(false, true, true)).toBe(false);
  });
  it('reads only a boolean as a choice', () => {
    expect(choiceOf(true)).toBe(true);
    expect(choiceOf(false)).toBe(false);
    expect(choiceOf(null)).toBeUndefined();
    expect(choiceOf('true')).toBeUndefined();
    expect(onOff(true)).toBe('On');
    expect(onOff(false)).toBe('Off');
  });
  it('“Workspace default” removes the key from the task: never a false', () => {
    const t = { ...task({ checkWork: true }), checkWork: undefined };
    const wire = JSON.parse(JSON.stringify(t));
    expect('checkWork' in wire).toBe(false);
  });
  it('a task’s choice is still carried over when the card moved on while the editor was open', () => {
    const opened = task({ stage: 'backlog' }), now = task({ stage: 'inProgress', branchSlug: 'run2' });
    expect(rebaseDraft({ ...opened, checkWork: true }, opened, now).checkWork).toBe(true);
    expect(rebaseDraft({ ...opened, checkWork: false }, opened, now).checkWork).toBe(false);
    const back = rebaseDraft({ ...task({ checkWork: true }), checkWork: undefined }, task({ checkWork: true }), task({ checkWork: true, stage: 'done' }));
    expect('checkWork' in JSON.parse(JSON.stringify(back))).toBe(false);
  });
  it('a new workspace follows the app’s task choices: its draft and its diff base hold none of the template’s', () => {
    const template = { name: 'Defaults', taskCheck: true, taskFinish: 'pullRequest', memoryGB: 8 };
    const seed = withoutAppDefaults(template);
    expect(seed).toEqual({ name: 'Defaults', memoryGB: 8 });
    expect(template.taskCheck).toBe(true); // not changed in place
  });
});


describe('what the host says in /state', () => {
  it('a host that can check gives every workspace row a taskCheck; one from before, none', () => {
    expect(stateChecks({ workspaces: [{ id: 'W1', taskCheck: false }] })).toBe(true);
    expect(stateChecks({ workspaces: [{ id: 'W1' }, { id: 'W2', taskCheck: true }] })).toBe(true);
    expect(stateChecks({ workspaces: [{ id: 'W1' }, { id: 'W2', taskCheck: 'yes' }] })).toBe(false);
    expect(stateChecks({ workspaces: [] })).toBe(false);
    expect(stateChecks(undefined)).toBe(false);
  });
  it('no row says: no menu items, up front', () => {
    const h = {};
    expect(hostChecks(h, { workspaces: [{ id: 'W1' }] })).toBe(false);
    expect(checkMenuItem(task(), hostChecks(h, { workspaces: [{ id: 'W1' }] }))).toBeNull();
    expect(checkMenuItem(task(), hostChecks(h, ST))).toEqual({ label: 'Check the Work', run: true });
  });
  it('labels “Workspace default” from the row', () => {
    expect(workspaceDefaultLabel(true)).toBe('Workspace default (On)');
    expect(workspaceDefaultLabel(false)).toBe('Workspace default (Off)');
    expect(workspaceDefaultLabel(undefined)).toBe('Workspace default');
  });
  it('approving: the task’s own choice, else the workspace row’s, else a merge', () => {
    expect(finishOf(task(), { taskFinish: 'pullRequest' })).toBe('pullRequest');
    expect(finishOf(task({ finish: 'merge' }), { taskFinish: 'pullRequest' })).toBe('merge');
    expect(finishOf(task({ finish: 'pullRequest' }), { taskFinish: 'merge' })).toBe('pullRequest');
    expect(finishOf(task(), undefined)).toBe('merge');
    expect(finishOf(task({ finish: 'later' }), { taskFinish: 'pullRequest' })).toBe('pullRequest');
  });
});
