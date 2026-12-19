// Files attached to a coding task (CodingTask.attachments; the bytes stay on
// the host), saved from the task editor as the macOS fat client does
// (FatClientController.sendTask): the task first — unassigned while files
// are to go up, so the dispatcher can't hand it out without them — then the
// removals (POST …/attachments/<id>/remove, never DELETE: an older host
// reads any DELETE under /tasks/<id> as "delete the task"), then each file
// in 6 MB pieces (its size with the first, so the host attaches it only once
// it is whole; a failure takes the part back), and only then the assignment.

import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import type { CodingTask, TaskAttachment } from './model';

/** Most files one task carries (TaskAttachment.maxCount). */
export const MAX_ATTACHMENTS = 20;
/** Largest file (DroppedFile.maxBytes). */
export const MAX_ATTACHMENT_BYTES = 512 * 1024 * 1024;
/** Raw bytes per request: base64 of a piece stays under the host's 16 MB body. */
export const ATTACHMENT_CHUNK = 6 * 1024 * 1024;

/** Attaching can change: not started yet (CodingTask.attachmentsEditable). */
export const attachmentsEditable = (t: CodingTask, starting: boolean) => (t.stage === 'backlog' || t.stage === 'planning') && !starting;

/** The pieces a file goes up in; one, empty, for an empty file. */
export function attachmentChunks(count: number, chunk = ATTACHMENT_CHUNK): [number, number][] {
  if (count <= 0) return [[0, 0]];
  const out: [number, number][] = [];
  for (let i = 0; i < count; i += chunk) out.push([i, Math.min(i + chunk, count)]);
  return out;
}

/** ByteCountFormatter(.file): decimal units, as Finder shows them. */
export function fileSize(n: number): string {
  if (n < 1000) return n === 1 ? '1 byte' : `${n} bytes`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let v = n / 1000, u = 0;
  while (v >= 1000 && u < units.length - 1) { v /= 1000; u++; }
  // Adaptive like ByteCountFormatter: KB whole, MB one decimal, GB and up two.
  const d = u === 0 ? 0 : u === 1 ? 1 : 2;
  return `${Number(v.toFixed(d))} ${units[u]}`;
}

/** Picked or dropped files sorted into what can go and what can't (a
 *  folder, unreadable, too big), capped at what the task still has room
 *  for. `refusal`: the red line under the list, or null. */
export function admitFiles(picked: { name: string; size: number; isFolder?: boolean }[], kept: number, pending: number) {
  const refused = picked.filter(f => f.isFolder || f.size > MAX_ATTACHMENT_BYTES).map(f => f.name);
  const ok = picked.filter(f => !f.isFolder && f.size <= MAX_ATTACHMENT_BYTES);
  const room = Math.max(0, MAX_ATTACHMENTS - kept - pending);
  const lines: string[] = [];
  if (refused.length) lines.push(`Not attached (a folder, unreadable, or over ${fileSize(MAX_ATTACHMENT_BYTES)}): ${refused.join(', ')}`);
  if (ok.length > room) lines.push(`A task can carry at most ${MAX_ATTACHMENTS} files.`);
  return { take: ok.slice(0, room), refusal: lines.length ? lines.join('\n') : null };
}

const isImageName = (name: string) => /\.(png|jpe?g|gif|heic|heif|webp|bmp|tiff?|svg)$/i.test(name);
export const isImageFile = (f: File) => f.type.startsWith('image/') || isImageName(f.name);

function b64(bytes: Uint8Array) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

type Req = Pick<RemoteHost, 'request'>;
const why = (e: any) => {
  const m = /^request failed \(HTTP (\d+)\)$/.exec(e?.message ?? '');
  return m ? `The host refused it (HTTP ${m[1]}).` : (e?.message || "The host didn't answer.");
};

/** Save `task` with its attachment changes; null when it all went, else why
 *  not (what went before stays). */
export async function saveTaskWithAttachments(host: Req, task: CodingTask, adding: File[], removing: string[]): Promise<string | null> {
  const assignLater = (adding.length > 0 || removing.length > 0) && !!task.assignment;
  const first: any = { ...task };
  delete first.attachments;   // the host keeps its own list
  if (assignLater) delete first.assignment;
  try {
    await host.request('POST', '/tasks', first);
    const base = `/tasks/${seg(task.id)}/attachments`;
    for (const id of removing) await host.request('POST', `${base}/${seg(id)}/remove`);
    for (const f of adding) {
      if (f.size > MAX_ATTACHMENT_BYTES) return `A file can be at most ${fileSize(MAX_ATTACHMENT_BYTES)}.`;
      let attachmentID: string | undefined;
      const giveUp = async (w: string) => {
        if (attachmentID) await host.request('POST', `${base}/${seg(attachmentID)}/remove`).catch(() => {});
        return w;
      };
      for (const [a, b] of attachmentChunks(f.size)) {
        const data = b64(new Uint8Array(await f.slice(a, b).arrayBuffer()));
        const body: any = attachmentID ? { data, append: attachmentID } : { data, name: f.name, isImage: isImageFile(f), size: f.size };
        let r: any;
        try { r = await host.request('POST', base, body, { timeoutMs: 120_000 } as any); } catch (e) { return giveUp(why(e)); }
        attachmentID ??= r?.attachment?.id;
        if (!attachmentID) return giveUp("The host didn't take the file.");
      }
    }
    if (assignLater && task.assignment) {
      const a = task.assignment;
      await host.request('POST', `/tasks/${seg(task.id)}/assign`, { kind: a.kind, id: a.id, label: a.label });
    }
    return null;
  } catch (e) {
    return why(e);
  }
}

export type { TaskAttachment };
