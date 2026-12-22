import { describe, it, expect } from 'vitest';
import {
  attachmentsOf, canChangeAttachments, checkAdd, probeAttachments, removeAttachment, uploadAttachment, saveTaskWithFiles, hostSaysAttachments, handOverSteps,
  PIECE_BYTES, MAX_FILE_BYTES, MAX_FILES, base64, formatSize,
} from '../src/features/boards/attachments';

// Files attached to a coding task: uploaded in pieces under the host's 16 MB
// body cap, removed with POST …/remove (an older host reads any DELETE under
// /tasks/{id} as "delete the task"), and offered only when the host has the
// routes.

type Call = { method: string; path: string; body: any; opts?: { timeoutMs?: number } };
function fakeHost(answer: (c: Call) => any) {
  const calls: Call[] = [];
  const request = async (method: string, path: string, body?: unknown, opts?: { timeoutMs?: number }) => {
    const c = { method, path, body, opts };
    calls.push(c);
    const r = answer(c);
    if (r instanceof Error) throw r;
    return r;
  };
  return { calls, request };
}
const file = (name: string, size: number, type = '') => ({
  name, size, type,
  slice: (a: number, b: number) => ({ arrayBuffer: async () => new Uint8Array(Math.max(0, b - a)).fill(7).buffer }),
});
const TASK = 'AAAAAAAA-0000-0000-0000-000000000001';

describe('uploadAttachment', () => {
  it('sends a big file as a first piece plus appends, each under the 16 MB body cap', async () => {
    const h = fakeHost(c => c.body.append ? { ok: true } : { ok: true, attachment: { id: 'X1', name: 'big.zip', size: 0, isImage: false } });
    const sizes: number[] = [];
    const a = await uploadAttachment(h.request, TASK, file('big.zip', PIECE_BYTES * 2 + 5), n => sizes.push(n));
    expect(a.id).toBe('X1');
    expect(h.calls.map(c => c.path)).toEqual(Array(3).fill(`/tasks/${TASK}/attachments`));
    // The total size goes with the first piece: the host publishes the file
    // only once that many bytes are in (CWE-459, no truncated file on a cut).
    expect(h.calls[0].body).toMatchObject({ name: 'big.zip', isImage: false, size: PIECE_BYTES * 2 + 5 });
    expect(h.calls[0].body.append).toBeUndefined();
    expect(h.calls.slice(1).map(c => c.body.append)).toEqual(['X1', 'X1']);
    const raw = h.calls.map(c => atob(c.body.data).length);
    expect(raw).toEqual([PIECE_BYTES, PIECE_BYTES, 5]);
    for (const c of h.calls) expect(JSON.stringify(c.body).length).toBeLessThan(16 * 1024 * 1024);
    expect(sizes).toEqual([PIECE_BYTES, PIECE_BYTES * 2, PIECE_BYTES * 2 + 5]);
  });

  it('gives each piece the time to go out at 256 kbit/s, and never less than 3 minutes', async () => {
    const h = fakeHost(c => c.body.append ? { ok: true } : { ok: true, attachment: { id: 'T', name: 'f', size: 0 } });
    await uploadAttachment(h.request, TASK, file('f', 5 * 1024 * 1024));
    // 5 MB is ~7 MB of base64: 218 s at 32 bytes/ms, past a flat 180 s.
    const t = h.calls[0].opts!.timeoutMs!;
    expect(t).toBe(Math.ceil(h.calls[0].body.data.length / 32) + 60_000);
    expect(t).toBeGreaterThan(270_000);
    const small = fakeHost(() => ({ ok: true, attachment: { id: 'S', name: 's', size: 0 } }));
    await uploadAttachment(small.request, TASK, file('s', 1000));
    expect(small.calls[0].opts!.timeoutMs).toBe(180_000);
  });

  it('marks images as images', async () => {
    const h = fakeHost(() => ({ ok: true, attachment: { id: 'I', name: 'a.png', size: 3, isImage: true } }));
    await uploadAttachment(h.request, TASK, file('a.png', 3, 'image/png'));
    expect(h.calls[0].body.isImage).toBe(true);
  });

  it('takes a half-sent file away again when a piece fails', async () => {
    const h = fakeHost(c => c.path.endsWith('/remove') ? { ok: true }
      : c.body.append ? new Error('The file couldn\'t be saved.') : { ok: true, attachment: { id: 'H', name: 'x', size: 0 } });
    await expect(uploadAttachment(h.request, TASK, file('x', PIECE_BYTES + 1))).rejects.toThrow("couldn't be saved");
    const last = h.calls[h.calls.length - 1];
    expect(last).toMatchObject({ method: 'POST', path: `/tasks/${TASK}/attachments/H/remove` });
  });

  it('refuses a file over 512 MB before sending anything', async () => {
    const h = fakeHost(() => ({ ok: true }));
    await expect(uploadAttachment(h.request, TASK, file('huge', MAX_FILE_BYTES + 1))).rejects.toThrow('512 MB');
    expect(h.calls).toHaveLength(0);
  });
});

describe('removeAttachment', () => {
  it('uses POST …/remove, never DELETE (an older host would delete the whole task)', async () => {
    const h = fakeHost(() => ({ ok: true, attachments: [] }));
    await removeAttachment(h.request, TASK, 'B2');
    expect(h.calls).toEqual([{ method: 'POST', path: `/tasks/${TASK}/attachments/B2/remove`, body: {} }]);
  });
});

describe('saveTaskWithFiles', () => {
  // Regression (CWE-362): the host's dispatcher starts an assigned backlog
  // task on its own, so a task saved WITH its assignment could start while
  // its files were still on the way, and lose them.
  const task: any = { id: TASK, title: 't', details: '', stage: 'backlog', profileID: 'p', repoPath: '~', tool: 'claude', comments: [], createdAt: '',
                      assignment: { kind: 'worktree', id: 'N', label: 'New agent' } };
  it('saves the task without its assignment and sends every file before returning', async () => {
    const h = fakeHost(c => c.path.endsWith('/attachments') ? { ok: true, attachment: { id: 'F', name: 'a' } } : { ok: true });
    await saveTaskWithFiles(h.request, task, undefined, ['OLD'], [file('a', 3)]);
    expect(h.calls[0].path).toBe('/tasks');
    expect(h.calls[0].body.assignment).toBeUndefined();
    expect(h.calls[0].body.title).toBe('t');
    expect(h.calls.map(c => c.path)).toEqual(['/tasks', `/tasks/${TASK}/attachments/OLD/remove`, `/tasks/${TASK}/attachments`]);
  });
  it("lifts the host's assignment while files travel, and gives it back if they fail", async () => {
    const was = { kind: 'session', id: 'S', label: '@s' } as const;
    const h = fakeHost(c => c.path.endsWith('/attachments') ? new Error('A task can carry at most 20 files.') : { ok: true });
    await expect(saveTaskWithFiles(h.request, task, was, [], [file('a', 3)])).rejects.toThrow('at most 20');
    expect(h.calls.map(c => [c.path, c.body])).toEqual([
      ['/tasks', expect.not.objectContaining({ assignment: expect.anything() })],
      [`/tasks/${TASK}/assign`, { kind: 'none' }],
      [`/tasks/${TASK}/attachments`, expect.objectContaining({ name: 'a' })],
      [`/tasks/${TASK}/assign`, { kind: 'session', id: 'S', label: '@s' }],
    ]);
  });
});

describe('handOverSteps', () => {
  // Regression (CWE-362): after the files went up the board posted the whole
  // task again, which reverted edits another client made meanwhile, undid a
  // start, or brought back a task deleted during the transfer.
  const assigned = { stage: 'backlog' as const, assignment: { kind: 'session' as const, id: 'S', label: '@s' } };
  it('after an upload: only the hand-over, never the document again', () => {
    expect(handOverSteps(assigned, 'save', true)).toEqual(['assign']);
    expect(handOverSteps({ stage: 'backlog' }, 'save', true)).toEqual([]);
    expect(handOverSteps({ stage: 'backlog' }, 'plan', true)).toEqual(['plan']);
  });
  it('a save without files posts the document as before', () => {
    expect(handOverSteps(assigned, 'save')).toEqual(['post', 'assign']);
    expect(handOverSteps({ stage: 'backlog' }, 'plan')).toEqual(['post', 'plan']);
  });
});

describe('probeAttachments', () => {
  it('an older host answers "unknown action": no attachments there', async () => {
    expect(await probeAttachments(fakeHost(() => new Error('unknown action')).request, TASK)).toBe(false);
  });
  it('a newer host refuses an empty upload as "data required": it takes them', async () => {
    const h = fakeHost(() => new Error('data required'));
    expect(await probeAttachments(h.request, TASK)).toBe(true);
    expect(h.calls[0]).toEqual({ method: 'POST', path: `/tasks/${TASK}/attachments`, body: {} });
  });
  it("a transport error can't tell", async () => {
    expect(await probeAttachments(fakeHost(() => new Error('connection reset')).request, TASK)).toBeUndefined();
  });
});

describe('the rules', () => {
  it("/state's taskAttachments flag, or a task with files, says the host takes them", () => {
    expect(hostSaysAttachments({ taskAttachments: true })).toBe(true);
    expect(hostSaysAttachments({ tasks: { tasks: [{ attachments: [{ id: 'a', name: 'x', size: 1 }] }] } })).toBe(true);
    expect(hostSaysAttachments({ tasks: { tasks: [{}] } })).toBe(false);
    expect(hostSaysAttachments(undefined)).toBe(false);
  });
  it('files change only in backlog or planning, and not while starting', () => {
    expect(canChangeAttachments({ stage: 'backlog' })).toBe(true);
    expect(canChangeAttachments({ stage: 'planning' })).toBe(true);
    expect(canChangeAttachments({ stage: 'backlog', startingAt: '2026-12-18T00:00:00Z' })).toBe(false);
    expect(canChangeAttachments({ stage: 'inProgress' })).toBe(false);
    expect(canChangeAttachments({ stage: 'done' })).toBe(false);
  });
  it('at most 20 files, 512 MB each', () => {
    expect(checkAdd(MAX_FILES - 1, [file('a', 1)])).toBeNull();
    expect(checkAdd(MAX_FILES, [file('a', 1)])).toMatch('at most 20');
    expect(checkAdd(0, [file('big.iso', MAX_FILE_BYTES + 1)])).toMatch('big.iso');
  });
  it('reads the task JSON list, absent meaning none', () => {
    expect(attachmentsOf({})).toEqual([]);
    expect(attachmentsOf({ attachments: [{ id: 'a', name: 'spec.pdf', size: 12345, isImage: false }, { bogus: 1 }] } as any))
      .toEqual([{ id: 'a', name: 'spec.pdf', size: 12345, isImage: false }]);
  });
  it('base64 and sizes', () => {
    expect(base64(new Uint8Array([104, 105]))).toBe('aGk=');
    expect(formatSize(512)).toBe('512 bytes');
    expect(formatSize(12345)).toBe('12 KB');
    expect(formatSize(6 * 1024 * 1024)).toBe('6.3 MB');
    expect(formatSize(482_133)).toBe('482 KB');
    expect(formatSize(1_204)).toBe('1 KB');
  });
});
