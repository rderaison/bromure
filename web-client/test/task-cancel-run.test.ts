import { describe, it, expect } from 'vitest';
import { cancelStillMeant, recallBody, type CodingTask } from '../src/features/boards/model';

// Finding CWE-367: a Cancel… dialog opened on A's run, confirmed after the
// task was taken back and handed to B, cancelled B's run.
const task = (over: Partial<CodingTask>): CodingTask => ({
  id: 't1', title: 'Fix the login redirect', stage: 'inProgress', createdAt: '2026-12-19T00:00:00Z',
  branchSlug: 'fix-the-login-redirect-261219-0100-a1b2',
  assignment: { kind: 'session', id: 's-a', label: '@wrong-one' },
  ...over,
} as CodingTask);

describe('Cancel… on an assigned card', () => {
  const asked = task({});

  it('sends the run the dialog named', () => {
    expect(recallBody(asked)).toEqual({ run: 'fix-the-login-redirect-261219-0100-a1b2' });
    expect(recallBody(task({ branchSlug: undefined }))).toEqual({});
  });

  it('asks again when the task went to someone else while the dialog was up', () => {
    const handedToB = task({ branchSlug: 'fix-the-login-redirect-261219-0102-c3d4',
                             assignment: { kind: 'session', id: 's-b', label: '@right-one' } as any });
    expect(cancelStillMeant(asked, handedToB)).toBe('ask-again');
    // Same run, even with a new note or question: it goes.
    expect(cancelStillMeant(asked, task({ assigneeNote: 'Looking at the router' }))).toBe('send');
    // No longer in progress (or gone): the host says why.
    expect(cancelStillMeant(asked, task({ stage: 'backlog', branchSlug: undefined, assignment: undefined }))).toBe('send');
    expect(cancelStillMeant(asked, undefined)).toBe('send');
  });
});
