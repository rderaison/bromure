// Files for an agent, copied into its workspace's drops folder before the
// message that names them goes: a chat's attachments, and a start's or a
// resume's too large to ride in the request. Each file is a job in the app's
// upload queue (two at a time, sent again after link trouble, a stop that
// removes what it wrote), read a slice at a time: of any size.

import type { RemoteHost } from '../../../core/remote/host';
import { writeGuestFile } from '../../../core/remote/chunkedWrite';
import { NOT_RUNNING, PieceSizer, checkSpace, opTimeout, wakeGroup } from '../../../core/remote/upload';
import { uploadQueue, type UploadJob, type UploadTarget } from '../../../core/remote/uploadQueue';
import { bytesToB64 } from '../../machines/util';
import { encodePiece } from '../../../core/remote/b64';

export const DROP_DIR = '/home/ubuntu/.bromure/drops';

export function dropStamp() {
  const d = new Date(), p = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}-`
    + crypto.randomUUID().slice(0, 8).toLowerCase();   // a drop's own names: its failed copy's cleanup can't hit another's
}
export function dropSafeName(name: string) {
  let s = [...name].map(c => /[\p{L}\p{N}._-]/u.test(c) ? c : '_').join('');
  while (s.includes('..')) s = s.replace('..', '_');
  return !s || s === '.' ? 'file' : s.slice(0, 120);
}

export interface StageResult {
  /** The guest paths, in the files' order (all of them, or none). */
  paths: string[];
  /** Files that couldn't be copied (all of them when the folder couldn't be made). */
  failed: string[];
  /** The user stopped the copies: nothing is sent, nothing said. */
  stopped: boolean;
  /** Why the first failure failed, when the guest said. */
  reason?: string;
  /** The workspace is off, and the host is too old to start it for a copy
   *  ("VM not running"). */
  notRunning?: boolean;
}

/** The guest file ops of a copy into `ws`, on the uploads' own connection. */
export const bulkOps = (host: RemoteHost, ws: string) =>
  (op: Record<string, unknown>, timeout = 30) => host.guestFileOp(ws, op, timeout, 'bulk');

/** Copy `files` into the drops folder of `ws`. All or nothing: when one
 *  fails or is stopped, the others are stopped and what they copied is
 *  removed. `jobs` hears the copies once they're queued (for chips). */
export async function stageIntoDrops(host: RemoteHost, ws: string, files: File[], kind: UploadTarget['kind'],
                                     jobs?: (j: UploadJob[]) => void): Promise<StageResult> {
  const paths: string[] = [];
  if (!files.length) return { paths, failed: [], stopped: false };
  const ops = bulkOps(host, ws);
  // The folder, then the copies: one wake for them all (`wake`, until one
  // op is answered).
  const wake = wakeGroup(ops);
  try { await wake()({ op: 'mkdir', path: DROP_DIR }); }
  catch (e: any) {
    return { paths, failed: files.map(f => f.name), stopped: false, reason: e?.message,
             ...(NOT_RUNNING.test(String(e?.message ?? '')) ? { notRunning: true } : {}) };
  }
  const stamp = dropStamp();
  const queued = files.map((f, n) => {
    const path = `${DROP_DIR}/${n}_${dropSafeName(stamp + '_' + f.name)}`;
    paths.push(path);
    return uploadQueue.add({
      name: f.name, total: f.size,
      target: { host: host.target.id, workspaceID: ws, dest: path, kind },
      run: async ctx => {
        const io = { signal: ctx.signal, waiting: ctx.waiting, chunk: new PieceSizer() };
        const mine = wake();
        await checkSpace(mine, DROP_DIR, f.size, f.name, io);
        // The path is this copy's own (stamped): a failure removes it.
        await writeGuestFile(f, path, undefined, mine, encodePiece, sent => ctx.progress(sent), false, io);
      },
    });
  });
  jobs?.(queued);
  // The first to fail or be stopped ends the others.
  const ends = await Promise.all(queued.map(j => j.done.then(s => {
    if (s.phase !== 'done') for (const o of queued) o.stop();
    return s;
  })));
  const failed = files.filter((_, i) => ends[i].phase === 'failed').map(f => f.name);
  const stopped = !failed.length && ends.some(s => s.phase === 'stopped');
  if (!failed.length && !stopped) return { paths, failed, stopped };
  // Not sent: the copies that went over aren't left behind — a stopped one
  // too, whose last piece was already on its way (a stop that came late).
  // The names are this drop's own: removing one that isn't there is harmless.
  for (let i = 0; i < queued.length; i++) {
    if (ends[i].phase !== 'failed') await ops({ op: 'remove', path: paths[i] }, opTimeout('remove')).catch(() => {});
  }
  // A failed job's own copy is removed by writeGuestFile; dismissed here, its
  // reason goes with the composer's notice.
  for (const j of queued) j.dismiss();
  const reason = ends.find(s => s.phase === 'failed')?.error;
  return { paths: [], failed: stopped ? [] : failed.length ? failed : files.map(f => f.name), stopped, reason,
           ...(NOT_RUNNING.test(reason ?? '') ? { notRunning: true } : {}) };
}

// ── files that ride in one request (a start, a resume) ───────────────────

/** The most of a request body a server reads (ResumeDelivery.hostReadBytes). */
export const REQUEST_MAX_BYTES = 16 * 1024 * 1024;
/** A file larger than this never rides in a request: it's copied first. */
export const INLINE_FILE_MAX = 8 * 1024 * 1024;

/** Only from an older host, which can't start a workspace for a copy. */
export const TOO_BIG_WHILE_OFF = 'These files are too big to send while the workspace is off. Start the workspace, then try again.';

export interface InlineAttachment { name: string; data: string; isImage: boolean }

const b64Length = (n: number) => 4 * Math.ceil(n / 3);

/** Whether `files` can go inside `body` as base64 attachments: none over
 *  INLINE_FILE_MAX, and the whole body within REQUEST_MAX_BYTES. Counted
 *  from the sizes, before anything is read. */
export function fitsInRequest(body: Record<string, unknown>, files: File[]): boolean {
  if (files.some(f => f.size > INLINE_FILE_MAX)) return false;
  const names = files.map(f => ({ name: f.name, data: '', isImage: f.type.startsWith('image/') }));
  const frame = new TextEncoder().encode(JSON.stringify({ ...body, attachments: names })).length;
  return frame + files.reduce((n, f) => n + b64Length(f.size), 0) <= REQUEST_MAX_BYTES;
}

/** A piece's length that keeps base64 pieces joinable (a multiple of 3). */
const ENCODE_PIECE = 3 << 20;

/** The base64 of a (small: fitsInRequest) file, read a slice at a time. */
export async function fileBase64(f: Blob): Promise<string> {
  const parts: string[] = [];
  for (let off = 0; off < f.size; off += ENCODE_PIECE) {
    parts.push(bytesToB64(new Uint8Array(await f.slice(off, Math.min(f.size, off + ENCODE_PIECE)).arrayBuffer())));
  }
  return parts.join('');
}

export async function inlineAttachments(files: File[]): Promise<InlineAttachment[]> {
  const out: InlineAttachment[] = [];
  for (const f of files) out.push({ name: f.name, data: await fileBase64(f), isImage: f.type.startsWith('image/') });
  return out;
}

/** The message with the staged files' paths after its words. */
export const withPaths = (words: string, paths: string[]) => (words ? words + ' ' + paths.join(' ') : paths.join(' '));
