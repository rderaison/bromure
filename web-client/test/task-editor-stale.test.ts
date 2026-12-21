import { describe, it, expect } from 'vitest';
import { movedOn, rebaseDraft, type CodingTask } from '../src/features/boards/model';
import { handOverSteps } from '../src/features/boards/attachments';

// Finding CWE-362: a backlog card started while its editor was open. Save
// used to post the editor's backlog copy over the running task.
const opened: CodingTask = {
  id: 't1', title: 'Fix it', details: 'old', stage: 'backlog', profileID: 'p', repoPath: '~/r', tool: 'claude',
  comments: [], createdAt: '2026-12-21T10:00:00Z', assignment: { kind: 'worktree', id: 'new', label: 'A new agent' } as any,
};
const running: CodingTask = {
  ...opened, stage: 'inProgress', startedAt: '2026-12-21T10:05:00Z', branchSlug: 'fix-it-kj7n',
  assignment: { kind: 'worktree', id: 'new', label: 'A new agent' } as any, sessionID: 's9',
};

describe('editor draft vs a card that moved on', () => {
  it('sees a start, a column change and a new run', () => {
    expect(movedOn(opened, opened)).toBe(false);
    expect(movedOn(opened, { ...opened, comments: [{} as any], updatedAt: 'x' })).toBe(false);
    expect(movedOn(opened, running)).toBe(true);
    expect(movedOn(opened, { ...opened, stage: 'inProgress' })).toBe(true);
    expect(movedOn(opened, { ...opened, startingAt: '2026-12-21T10:04:00Z' })).toBe(true);
    expect(movedOn(running, { ...running, branchSlug: 'fix-it-2' })).toBe(true);
  });

  it('carries the text edits over to the running card, and nothing that would undo the start', () => {
    const draft: CodingTask = { ...opened, title: 'Fix it now', details: 'new', assignment: undefined, repoPath: '~/other', finish: 'pullRequest' };
    const t = rebaseDraft(draft, opened, running);
    expect(t.stage).toBe('inProgress');
    expect(t.branchSlug).toBe('fix-it-kj7n');
    expect(t.sessionID).toBe('s9');
    expect(t.startedAt).toBe(running.startedAt);
    expect(t.assignment).toEqual(running.assignment);
    expect(t.repoPath).toBe('~/r');
    expect([t.title, t.details, t.finish]).toEqual(['Fix it now', 'new', 'pullRequest']);
    // Saving it again posts the running card and assigns nothing.
    expect(handOverSteps(t, 'save')).toEqual(['post']);
  });

  it('keeps what another client changed in fields the user left alone', () => {
    const now = { ...running, details: 'edited elsewhere' };
    const t = rebaseDraft({ ...opened, title: 'Mine' }, opened, now);
    expect([t.title, t.details]).toEqual(['Mine', 'edited elsewhere']);
  });
});
