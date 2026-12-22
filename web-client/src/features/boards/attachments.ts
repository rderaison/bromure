// Files attached to a coding task: the host keeps the bytes, copies them onto
// the agent's machine when the task runs, and lists their paths in the brief.
//
//   GET /tasks, /state      task.attachments = [{id, name, size, isImage}] (absent: none)
//   POST /tasks/{id}/attachments           {name, data (base64), isImage, size} → {attachment, attachments, pending?}
//                                          {append: attachmentID, data}   (the next piece)
//   POST /tasks/{id}/attachments/{aid}/remove                             → {attachments}
//
// Never DELETE /tasks/{id}/attachments/{aid}: a host from before attachments
// reads any DELETE under /tasks/{id} as "delete the task". The POST …/remove
// form only gets "unknown action" there.

import type { CodingTask, Assignment } from './model';

export interface TaskAttachment { id: string; name: string; size: number; isImage: boolean }

/** The host's limits (TaskAttachmentStore). */
export const MAX_FILES = 20;
export const MAX_FILE_BYTES = 512 * 1024 * 1024;
/** Raw bytes per request: base64 makes 6 MB into 8 MB, under the host's 16 MB body cap (the Mac sends the same). */
export const PIECE_BYTES = 6 * 1024 * 1024;

export type Request = (method: string, path: string, body?: unknown, opts?: { timeoutMs?: number }) => Promise<any>;

const seg = (s: string) => encodeURIComponent(s);

export function attachmentsOf(t?: Partial<CodingTask> | null): TaskAttachment[] {
  const list = (t as any)?.attachments;
  if (!Array.isArray(list)) return [];
  return list.filter((a: any) => a && typeof a.id === 'string' && typeof a.name === 'string')
    .map((a: any) => ({ id: a.id, name: a.name, size: Number(a.size) || 0, isImage: !!a.isImage }));
}

/** /state says the host takes attachments (`taskAttachments: true`), or a task already carries some. */
export const hostSaysAttachments = (st: any) =>
  st?.taskAttachments === true || ((st?.tasks?.tasks ?? []) as any[]).some(t => attachmentsOf(t).length > 0);

/** Files can change only before the task starts: backlog or planning, and not "Starting…". */
export const canChangeAttachments = (t: Pick<CodingTask, 'stage'> & { startingAt?: string }) =>
  (t.stage === 'backlog' || t.stage === 'planning') && !t.startingAt;

/** A host from before attachments answers the new routes with "unknown action". */
export const isUnsupported = (e: unknown) => /unknown action/i.test(errorText(e));

export const errorText = (e: unknown) =>
  typeof e === 'string' ? e : (e as any)?.message ?? String(e ?? '');

/**
 * Whether the host takes attachments, asked with a task it has: an empty POST
 * attaches nothing (a newer host refuses it as "data required", an older one
 * as "unknown action"). undefined when it can't tell.
 */
export async function probeAttachments(request: Request, existingTaskID: string): Promise<boolean | undefined> {
  try {
    await request('POST', `/tasks/${seg(existingTaskID)}/attachments`, {});
    return true;
  } catch (e) {
    if (isUnsupported(e)) return false;
    const msg = errorText(e);
    // Refused for a reason only the new route gives: it's there.
    if (/data required|name required|attachment|started|no longer exists|at most/i.test(msg)) return true;
    return undefined;
  }
}

/** Why these files can't join `kept` attachments, or null when they can. */
export function checkAdd(keptCount: number, files: { name: string; size: number }[]): string | null {
  if (keptCount + files.length > MAX_FILES) return `A task can carry at most ${MAX_FILES} files.`;
  const big = files.find(f => f.size > MAX_FILE_BYTES);
  if (big) return `“${big.name}” is too large: a file can be at most 512 MB.`;
  return null;
}

export function base64(bytes: Uint8Array): string {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

export interface UploadFile { name: string; size: number; type?: string; slice(start: number, end: number): { arrayBuffer(): Promise<ArrayBuffer> } }

/**
 * Upload one file in pieces: the first creates the attachment, the rest append
 * to it. A piece that fails takes the half-sent attachment away again.
 */
export async function uploadAttachment(request: Request, taskID: string, file: UploadFile,
                                       onProgress?: (sent: number) => void): Promise<TaskAttachment> {
  if (file.size > MAX_FILE_BYTES) throw new Error('A file can be at most 512 MB.');
  const path = `/tasks/${seg(taskID)}/attachments`;
  const piece = async (off: number) => base64(new Uint8Array(await file.slice(off, Math.min(file.size, off + PIECE_BYTES)).arrayBuffer()));
  // Each piece gets the time to go out at 256 kbit/s, and a minute more:
  // a 5 MB file is 7 MB of base64, 218 s there, past a flat 3 minutes.
  const opts = (b64: string) => ({ timeoutMs: Math.max(180_000, Math.ceil(b64.length / 32) + 60_000) });
  // `size`: the host keeps the file aside until exactly that many bytes are
  // in, so an interrupted upload never leaves a truncated file for the agent.
  const data0 = await piece(0);
  const first = await request('POST', path, { name: file.name, data: data0, isImage: !!file.type?.startsWith('image/'), size: file.size }, opts(data0));
  const att = first?.attachment;
  if (!att || typeof att.id !== 'string') throw new Error(first?.error ?? "The file couldn't be saved.");
  let sent = Math.min(file.size, PIECE_BYTES);
  onProgress?.(sent);
  try {
    for (let off = PIECE_BYTES; off < file.size; off += PIECE_BYTES) {
      const data = await piece(off);
      await request('POST', path, { append: att.id, data }, opts(data));
      sent = Math.min(file.size, off + PIECE_BYTES);
      onProgress?.(sent);
    }
  } catch (e) {
    await removeAttachment(request, taskID, att.id).catch(() => {});
    throw e;
  }
  return { id: att.id, name: String(att.name ?? file.name), size: Number(att.size ?? file.size) || file.size, isImage: !!att.isImage };
}

/**
 * Save a task and its file changes, before anyone may start it. The host's
 * dispatcher starts an assigned backlog task on its own (every few seconds),
 * not only when it's assigned, so the task goes up without its assignment and
 * an assignment it already had is lifted while the files travel; the caller
 * hands the task over (assign or plan) once this resolves. On a failure the
 * host's previous assignment is put back.
 */
export async function saveTaskWithFiles(request: Request, task: CodingTask, hostAssignment: Assignment | undefined,
                                        removing: string[], adding: UploadFile[], hooks: {
  removed?: (id: string) => void; added?: (f: UploadFile) => void; progress?: (f: UploadFile, sent: number) => void;
} = {}) {
  const { assignment: _held, ...unassigned } = task;
  void _held;
  await request('POST', '/tasks', unassigned);
  const id = seg(task.id);
  if (hostAssignment) await request('POST', `/tasks/${id}/assign`, { kind: 'none' });
  try {
    for (const aid of removing) { await removeAttachment(request, task.id, aid); hooks.removed?.(aid); }
    for (const f of adding) {
      await uploadAttachment(request, task.id, f, n => hooks.progress?.(f, n));
      hooks.added?.(f);
    }
  } catch (e) {
    if (hostAssignment) {
      const a = hostAssignment;
      await request('POST', `/tasks/${id}/assign`, { kind: a.kind, id: a.id, label: a.label }).catch(() => {});
    }
    throw e;
  }
}

/**
 * What the board sends when the editor hands a task over. `saved`: the
 * document and its files already went up (saveTaskWithFiles), so it is NOT
 * posted again: that would revert another client's edits made during the
 * transfer, undo a start, or bring back a task deleted meanwhile (CWE-362).
 */
export function handOverSteps(t: Pick<CodingTask, 'stage' | 'assignment'>, how: 'save' | 'plan', saved?: boolean): ('post' | 'assign' | 'plan')[] {
  const steps: ('post' | 'assign' | 'plan')[] = saved ? [] : ['post'];
  if (how === 'plan') steps.push('plan');
  else if (t.stage === 'backlog' && t.assignment) steps.push('assign');
  return steps;
}

/** POST …/{aid}/remove, never DELETE (see the top of this file). */
export function removeAttachment(request: Request, taskID: string, attachmentID: string) {
  return request('POST', `/tasks/${seg(taskID)}/attachments/${seg(attachmentID)}/remove`, {});
}

/** ByteCountFormatter (.file) as the Mac shows it: decimal units, KB whole,
 *  MB to one decimal, GB to two. */
export function formatSize(n: number) {
  if (n < 1000) return `${n} bytes`;
  if (n < 1e6) return `${Math.round(n / 1e3)} KB`;
  if (n < 1e9) return `${(n / 1e6).toFixed(1)} MB`;
  return `${(n / 1e9).toFixed(2)} GB`;
}
