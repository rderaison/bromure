// Large uploads into a guest (or a Sidecar machine), one piece per file-
// service `write`, any size, through a link that may drop. The rules are the
// Mac's (wt/large-uploads), so every client behaves alike:
//
// - The first write (append false) creates or truncates the file: it can
//   always be sent again. Its answer carries `size` on an agent that takes
//   PLACED writes: a later piece then goes as `append: true, offset: N`,
//   which writes it at byte N, so sending it again is harmless. The agent
//   never creates the file on such a write (a late piece after a stop must
//   fail) and refuses an N past the file's end. An agent whose first answer
//   has no `size` is older: it ignores `offset` and appends, so a later
//   piece there is never sent twice (it would be doubled): it fails as
//   before.
// - Pieces start at 1 MB, double up to 6 MB when one took under 1.5 s, and
//   halve down to 256 KB when one took over 8 s.
// - Link trouble (never the guest's own refusal, ENOSPC or EACCES): wait 1,
//   2, 4, 8, then 15 s, up to 23 tries a piece (about 5 minutes, counted in
//   tries so a laptop's sleep doesn't use them up), and send it again.
// - Free space is asked before copies of 64 MB or more.
//
// Only the piece on its way is held: a File is read with `slice`, a stream
// (a folder's archive) one piece at a time, so nothing of any size sits
// whole in memory.

import { ControlError } from '../control/http';

/** A guest file-service call (`POST /vms/<id>/file`). */
export type GuestFileOp = (op: Record<string, unknown>, timeoutSec?: number) => Promise<unknown>;

export const PIECE_START = 1 << 20;
export const PIECE_MAX = 6 << 20;
export const PIECE_MIN = 256 << 10;
const FAST_MS = 1500, SLOW_MS = 8000;

/** The piece length for the next write, from how long the last one took. */
export class PieceSizer {
  size = PIECE_START;
  took(ms: number, length: number) {
    // A short last piece says nothing about the link.
    if (length < this.size) return;
    if (ms < FAST_MS) this.size = Math.min(PIECE_MAX, this.size * 2);
    else if (ms > SLOW_MS) this.size = Math.max(PIECE_MIN, this.size / 2);
  }
}

/** How long each op may take on the guest, s. */
export function opTimeout(op: string): number {
  if (op === 'write') return 180;
  if (op === 'untar' || op === 'rename' || op === 'remove') return 3600;
  return 30;
}

/** The waits between tries, s: 1, 2, 4, 8, then 15. */
export const RETRY_DELAYS_S = [1, 2, 4, 8];
export const RETRY_LONG_S = 15;
/** Resends of one piece before it fails (about 5 minutes of waits). */
export const RETRY_TRIES = 23;
export const retryDelayS = (attempt: number) => RETRY_DELAYS_S[attempt] ?? RETRY_LONG_S;

/** Asked before a copy this large. */
export const SPACE_CHECK_BYTES = 64 << 20;

/** Words in a failure that come from the way there, not from the guest's
 *  filesystem. A server that couldn't reach the guest answers 409 with its
 *  own text (a timed-out vsock exchange, a VM restarting). */
const LINK_WORDS = /timed? ?out|timeout|connection (lost|reset|refused|closed)|broken pipe|not reachable|isn't answering|is starting|ECONNRESET|EPIPE/i;

/** The guest refused (its errno, or a Sidecar's strerror), or the server
 *  did on its behalf: never sent again. Everything else on the way there —
 *  a dropped or dead connection, a timeout, a server or proxy error, a
 *  server that couldn't reach the guest — is link trouble. */
export function linkTrouble(e: unknown): boolean {
  if (e instanceof UploadStopped) return false;
  if (e instanceof ControlError) {
    if (e.status === 0 || e.status >= 500) return true;
    const text = e.message.trim();
    if (/^\[errno \d+\]/i.test(text) || /^commandFailed\(exitCode: -?\d+, stderr: "\[errno/i.test(text)) return false;
    return LINK_WORDS.test(text);
  }
  const code = (e as any)?.code;
  if (code === 'dead' || code === 'closed') return true;
  // Not an answer at all: the dial, the SSH handshake, a closed link.
  return !(e as any)?.status && /disconnected|connection|socket|network|timed? ?out|closed|ECONN|EPIPE|dial/i.test(String((e as any)?.message ?? e));
}

export class UploadStopped extends Error {
  constructor() { super('Stopped'); this.name = 'UploadStopped'; }
}

/** The answer to a first write came without `size`: the agent appends
 *  whatever `offset` says, so a piece whose answer was lost can't be sent
 *  again. */
export class OldAgentLinkLost extends Error {
  constructor(cause: unknown) {
    super(`The connection dropped while copying, and the machine's Bromure is too old to pick up where it stopped: ${String((cause as any)?.message ?? cause)}. Update Bromure on that server, restart the machine, and try again.`);
    this.name = 'OldAgentLinkLost';
  }
}

export interface RetryIO {
  /** Set when the user stopped the copy. */
  signal?: AbortSignal;
  /** True while waiting out link trouble, false once it answers again. */
  waiting?: (on: boolean) => void;
  /** Injected in tests. */
  sleep?: (ms: number, signal?: AbortSignal) => Promise<void>;
}

export function sleep(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) { reject(new UploadStopped()); return; }
    const t = setTimeout(() => { signal?.removeEventListener('abort', stop); resolve(); }, ms);
    const stop = () => { clearTimeout(t); reject(new UploadStopped()); };
    signal?.addEventListener('abort', stop, { once: true });
  });
}

const checkStopped = (signal?: AbortSignal) => { if (signal?.aborted) throw new UploadStopped(); };

/** `run`, again after link trouble when `resendable`: the waits of
 *  retryDelayS, at most RETRY_TRIES resends. A refusal, a stop, or link
 *  trouble on an op that mustn't be sent twice ends it at once. */
export async function retrying<T>(io: RetryIO, resendable: boolean, run: () => Promise<T>): Promise<T> {
  const wait = io.sleep ?? sleep;
  let waitingShown = false;
  try {
    for (let attempt = 0; ; attempt++) {
      checkStopped(io.signal);
      try {
        return await run();
      } catch (e) {
        if (io.signal?.aborted) throw new UploadStopped();
        if (!resendable || !linkTrouble(e) || attempt >= RETRY_TRIES) throw e;
        if (!waitingShown) { waitingShown = true; io.waiting?.(true); }
        await wait(retryDelayS(attempt) * 1000, io.signal);
      }
    }
  } finally {
    if (waitingShown) io.waiting?.(false);
  }
}

// ── sources ─────────────────────────────────────────────────────────────

/** Bytes to send, in pieces of the length asked. A read shorter than asked
 *  (an empty one included) means the end. */
export interface ByteSource {
  read(n: number): Promise<Uint8Array>;
  /** The source isn't needed any more (a failure, a stop). */
  close?(reason?: unknown): void;
}

/** A File (any Blob): each piece is its own `slice`, read from disk when
 *  asked, never the whole file. */
export function blobSource(b: Blob): ByteSource {
  let off = 0;
  return {
    async read(n) {
      if (off >= b.size) return new Uint8Array(0);
      const end = Math.min(b.size, off + n);
      const bytes = new Uint8Array(await b.slice(off, end).arrayBuffer());
      off = end;
      return bytes;
    },
  };
}

/** A stream (a folder's .tgz, made as it is read), cut into pieces of the
 *  length asked. Holds at most one piece plus one of the stream's chunks. */
export function streamSource(s: ReadableStream<Uint8Array>): ByteSource {
  const reader = s.getReader();
  let rest: Uint8Array = new Uint8Array(0);
  let ended = false;
  return {
    async read(n) {
      const out = new Uint8Array(n);
      let fill = 0;
      while (fill < n) {
        if (!rest.length) {
          if (ended) break;
          const { done, value } = await reader.read();
          if (done) { ended = true; break; }
          rest = value;
          continue;
        }
        const k = Math.min(n - fill, rest.length);
        out.set(rest.subarray(0, k), fill);
        fill += k; rest = rest.subarray(k);
      }
      return fill === n ? out : out.slice(0, fill);
    },
    close(reason) {
      reader.cancel(reason).catch(() => {});
      try { reader.releaseLock(); } catch {}
    },
  };
}

// ── the copy ────────────────────────────────────────────────────────────

export interface PieceOptions extends RetryIO {
  fileOp: GuestFileOp;
  encode: (b: Uint8Array) => string | Promise<string>;
  /** Fixed pieces (tests), or the sizer (default: 1 MB, doubling/halving). */
  chunk?: number | PieceSizer;
  /** The first write creates the file owner-only (an upload's staging file, CWE-200). */
  staged?: boolean;
  /** Bytes the guest has. */
  progress?: (sent: number) => void;
  /** The first write succeeded: the file exists. */
  created?: () => void;
  now?: () => number;
}

/** Copy `src` into the guest file `path`, piece after piece, each sent again
 *  after link trouble when that's safe (see the top). At least one write is
 *  made, so an empty source still creates the file. Returns the bytes sent. */
export async function writePieces(src: ByteSource, path: string, o: PieceOptions): Promise<number> {
  const sizer = o.chunk instanceof PieceSizer ? o.chunk : null;
  const fixed = typeof o.chunk === 'number' ? o.chunk : 0;
  const s = sizer ?? (fixed ? null : new PieceSizer());
  const now = o.now ?? (() => performance.now());
  let off = 0;
  /** The agent takes placed writes: known from the first answer. */
  let placed = false;
  try {
    for (let first = true; ; first = false) {
      checkStopped(o.signal);
      const want = s ? s.size : fixed;
      const bytes = await src.read(want);
      // The encoder may move the bytes elsewhere (a worker): their length first.
      const length = bytes.length;
      if (!first && length === 0) break;
      const data = await o.encode(bytes);
      const op: Record<string, unknown> = first
        ? { op: 'write', path, data, append: false, ...(o.staged ? { staged: true } : {}) }
        : { op: 'write', path, data, append: true, ...(placed ? { offset: off } : {}) };
      const t0 = now();
      let answer: any;
      try {
        answer = await retrying(o, first || placed, () => o.fileOp(op, opTimeout('write')));
      } catch (e) {
        if (!first && !placed && linkTrouble(e) && !o.signal?.aborted) throw new OldAgentLinkLost(e);
        throw e;
      }
      if (first) { placed = typeof answer?.size === 'number'; o.created?.(); }
      if (placed && typeof answer?.size === 'number' && answer.size !== off + length) {
        throw new Error('The file changed on the machine while it was being copied. Try again.');
      }
      s?.took(now() - t0, length);
      off += length;
      o.progress?.(off);
      if (length < want) break;
    }
    return off;
  } catch (e) {
    src.close?.(e);
    throw e;
  }
}

/** A byte count as the Files pane writes it (util.fileBytes, the Mac's
 *  ByteCountFormatter.file): decimal units, one decimal under 100. */
export function formatBytes(b: number): string {
  if (b < 1000) return b === 0 ? 'Zero KB' : `${b} bytes`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let v = b / 1000, i = 0;
  while (v >= 1000 && i < units.length - 1) { v /= 1000; i++; }
  // "20 GB", not "20.0 GB" (ByteCountFormatter drops a zero decimal).
  return `${v >= 100 || i === 0 ? Math.round(v) : v.toFixed(1).replace(/\.0$/, '')} ${units[i]}`;
}

/** Room for `need` bytes in `dir`, asked when the copy is large enough. An
 *  agent too old for `space` (or a host that can't say) skips the check. */
export async function checkSpace(fileOp: GuestFileOp, dir: string, need: number, name: string, io: RetryIO = {}) {
  if (need < SPACE_CHECK_BYTES) return;
  let free: unknown;
  try {
    const r: any = await retrying(io, true, () => fileOp({ op: 'space', path: dir }, opTimeout('space')));
    free = r?.free;
  } catch (e) {
    if (e instanceof UploadStopped) throw e;
    return;               // "unknown file op", or the question failed: copy and see
  }
  if (typeof free === 'number' && free < need) {
    throw new NoRoom(`Not enough room for “${name}”: it needs ${formatBytes(need)}, and the machine has ${formatBytes(free)} free.`);
  }
}
export class NoRoom extends Error { constructor(m: string) { super(m); this.name = 'NoRoom'; } }

/** A file the first `rename` already moved: asked again after its answer
 *  was lost, the guest says the source isn't there (Python's errno 2, a
 *  Sidecar Mac's strerror, a Windows Sidecar's own text). */
const NO_SUCH_FILE = /\[Errno 2\]|no such file|The system cannot find/i;

/** `rename`, asked again when its answer is lost; on a repeat, "no such
 *  file" means the first had worked. */
export async function renameRetrying(fileOp: GuestFileOp, path: string, dest: string, io: RetryIO = {}) {
  let tries = 0;
  await retrying(io, true, async () => {
    try {
      await fileOp({ op: 'rename', path, dest }, opTimeout('rename'));
    } catch (e) {
      if (tries++ > 0 && !linkTrouble(e) && NO_SUCH_FILE.test(String((e as any)?.message ?? e))) return;
      throw e;
    }
  });
}

/** `remove`, asked again after link trouble (a stop's .part file). */
export function removeRetrying(fileOp: GuestFileOp, path: string, io: Omit<RetryIO, 'signal'> = {}) {
  return retrying(io, true, () => fileOp({ op: 'remove', path }, opTimeout('remove')));
}

// ── waking an off workspace for a copy ─────────────────────────────────────

/** An op that may boot the workspace first: a boot can take minutes. */
export const WAKE_TIMEOUT_S = 600;
/** An older host's answer to a file op for a workspace that isn't on (it
 *  ignores `wake`). */
export const NOT_RUNNING = /^VM not running\b/i;

/** One drop's file ops (all its files: they share it), each carrying
 *  `"wake": true` (the host starts an off or suspended workspace, waits for
 *  its guest, then runs it) until one is answered: after that the workspace
 *  was on, and one the user stops in the middle stays stopped — the drop's
 *  later pieces and later files fail as they would. A new drop is a new ask
 *  and may wake it. Never on `remove` (a cleanup doesn't boot anything).
 *  Link trouble isn't an answer: the op sent again still wakes. Two files
 *  of a drop side by side may both carry it until the first answer.
 *  `wakeGroup(ops)` is the drop's; each copy takes its view with its own
 *  `starting` (true while its first op is out, false once the drop is
 *  answered). */
export function wakeGroup<F extends GuestFileOp>(ops: F): (starting?: (on: boolean) => void) => F {
  let answered = false;
  return starting => {
    let shown = false;
    const show = (on: boolean) => { if (shown !== on) { shown = on; starting?.(on); } };
    return (async (op: Record<string, unknown>, timeout = 30) => {
      if (answered || op.op === 'remove') { if (answered) show(false); return ops(op, timeout); }
      show(true);
      try {
        const r = await ops({ ...op, wake: true }, Math.max(timeout, WAKE_TIMEOUT_S));
        answered = true; show(false);
        return r;
      } catch (e) {
        if (!linkTrouble(e)) { answered = true; show(false); }
        throw e;
      }
    }) as F;
  };
}

/** A single copy's ops (wakeGroup of its own). */
export const waking = <F extends GuestFileOp>(ops: F, starting?: (on: boolean) => void): F => wakeGroup(ops)(starting);
