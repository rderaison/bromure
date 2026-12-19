import { describe, it, expect } from 'vitest';
import { attachmentChunks, fileSize, admitFiles, saveTaskWithAttachments, ATTACHMENT_CHUNK, MAX_ATTACHMENT_BYTES } from '../src/features/boards/attachments';
import { doneText } from '../src/features/boards/model';

// Files attached to coding tasks, saved over the control socket as the macOS
// fat client does (FatClientController.sendTask).

describe('attachment pieces and sizes', () => {
  it('splits a file in 6 MB pieces; an empty file is one empty piece', () => {
    expect(attachmentChunks(0)).toEqual([[0, 0]]);
    expect(attachmentChunks(ATTACHMENT_CHUNK + 1)).toEqual([[0, ATTACHMENT_CHUNK], [ATTACHMENT_CHUNK, ATTACHMENT_CHUNK + 1]]);
  });
  it('formats sizes like ByteCountFormatter(.file)', () => {
    expect(fileSize(1_204)).toBe('1 KB');
    expect(fileSize(482_133)).toBe('482 KB');
    expect(fileSize(MAX_ATTACHMENT_BYTES)).toBe('536.9 MB');
  });
  it('refuses folders and big files, and caps at 20', () => {
    const r = admitFiles([{ name: 'dir', size: 0, isFolder: true }, { name: 'a', size: 1 }, { name: 'b', size: 1 }], 18, 1);
    expect(r.take.map(f => f.name)).toEqual(['a']);
    expect(r.refusal).toBe('Not attached (a folder, unreadable, or over 536.9 MB): dir\nA task can carry at most 20 files.');
  });
});

describe('saving a task with attachments', () => {
  const task: any = { id: 'T', title: 't', stage: 'backlog', assignment: { kind: 'session', id: 'S', label: '@a' }, attachments: [{ id: 'old' }] };
  it('saves unassigned, removes, uploads in pieces, then assigns', async () => {
    const calls: [string, string, any][] = [];
    const host: any = { request: async (m: string, p: string, b: any) => { calls.push([m, p, b]); return p.endsWith('/attachments') ? { attachment: { id: 'N' } } : {}; } };
    const f = new File([new Uint8Array(5)], 'x.png', { type: 'image/png' });
    expect(await saveTaskWithAttachments(host, task, [f], ['old'])).toBeNull();
    expect(calls.map(c => c[1])).toEqual(['/tasks', '/tasks/T/attachments/old/remove', '/tasks/T/attachments', '/tasks/T/assign']);
    expect(calls[0][2].assignment).toBeUndefined();
    expect(calls[0][2].attachments).toBeUndefined();
    expect(calls[2][2]).toMatchObject({ name: 'x.png', isImage: true, size: 5 });
    expect(calls[3][2]).toEqual({ kind: 'session', id: 'S', label: '@a' });
  });
  it('a refused piece gives the file up and says why; no assignment', async () => {
    const calls: string[] = [];
    const host: any = { request: async (_m: string, p: string) => { calls.push(p); if (p === '/tasks/T/attachments') throw new Error('request failed (HTTP 413)'); return {}; } };
    const why = await saveTaskWithAttachments(host, task, [new File(['a'], 'a.txt')], []);
    expect(why).toBe('The host refused it (HTTP 413).');
    expect(calls).not.toContain('/tasks/T/assign');
  });
});

describe('Done card outcome', () => {
  it('says what became of the checkout', () => {
    const t: any = { stage: 'done', completion: { merged: { target: 'main', verified: true } }, checkoutRemoved: true };
    expect(doneText(t)).toBe('Merged into main · branch and checkout removed');
    expect(doneText({ ...t, checkoutRemoved: false })).toBe('Merged into main · branch and checkout kept');
    expect(doneText({ ...t, checkoutRemoved: undefined })).toBe('Merged into main');
  });
});
