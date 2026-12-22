// Sync 2's conversation reads (TranscriptSync.swift): the client says which
// bytes it holds, the server sends only what came after, compressed.
import { inflateRaw } from '../control/http';

/** Part of a conversation: all of it from byte `start` on. */
export interface TranscriptCopy { start: number; data: Uint8Array }

const end = (c: TranscriptCopy) => c.start + c.data.length;
export const TAIL_BYTES = 131_072;
const MAX_SIZE = 512 * 1024 * 1024;

export async function sha256(d: Uint8Array): Promise<string> {
  const h = new Uint8Array(await crypto.subtle.digest('SHA-256', d as BufferSource));
  return [...h].map(b => b.toString(16).padStart(2, '0')).join('');
}

export async function syncRequest(have: TranscriptCopy | null, page?: number, background = false): Promise<Record<string, unknown>> {
  const body: Record<string, unknown> = { start: have?.start ?? 0, end: have ? end(have) : 0 };
  if (have?.data.length) body.sum = await sha256(have.data);
  if (page) body.page = page;
  if (background) body.background = true;
  return body;
}

/** `have` brought up to date by the server's answer; null when it makes no sense. */
export async function applySync(reply: any, have: TranscriptCopy | null): Promise<TranscriptCopy | null> {
  const { size, from, z } = reply ?? {};
  if (!Number.isInteger(size) || !Number.isInteger(from) || from < 0 || size < from || size > MAX_SIZE) return null;
  let rest = new Uint8Array(0);
  if (typeof z === 'string') {
    try { rest = new Uint8Array(await inflateRaw(Uint8Array.from(atob(z), c => c.charCodeAt(0)))); } catch { return null; }
  }
  if (from + rest.length !== size) return null;
  if (have?.data.length && from === end(have)) {
    const data = new Uint8Array(have.data.length + rest.length);
    data.set(have.data); data.set(rest, have.data.length);
    return { start: have.start, data };
  }
  return { start: from, data: rest };
}

type Request = (body: Record<string, unknown>) => Promise<any>;

/** The conversations held for one server, the latest used first to stay. */
export class TranscriptCopies {
  /** The server has no such route (an older one): asked again after a
   *  minute, it may have been updated or the answer was a passing error. */
  private oldServerUntil = 0;
  private copies = new Map<string, TranscriptCopy>();
  private running = new Map<string, Promise<unknown>>();
  constructor(private limit = 96 * 1024 * 1024, private now = () => Date.now()) {}

  /** The conversation up to date (`page`: its last part will do when none is
   *  held); null when it can't be read, undefined when the server can't sync. */
  read(id: string, request: Request, page?: number, background = false): Promise<TranscriptCopy | null | undefined> {
    // One read of a conversation at a time: the next starts from it.
    const next = (this.running.get(id) ?? Promise.resolve()).then(() => this.readNow(id, request, page, background));
    const settled = next.catch(() => {});
    this.running.set(id, settled);
    void settled.then(() => { if (this.running.get(id) === settled) this.running.delete(id); });
    return next;
  }

  private async readNow(id: string, request: Request, page?: number, background = false) {
    if (this.now() < this.oldServerUntil) return undefined;
    let have = this.copies.get(id) ?? null;
    if (!page && have && have.start > 0) have = null;   // all of it is asked for
    const reply = await request(await syncRequest(have, page, background));
    if (reply?.transcriptSync !== true) { this.oldServerUntil = this.now() + 60_000; return undefined; }
    const c = reply.error ? null : await applySync(reply, have);
    if (!c?.data.length) return null;
    this.copies.delete(id);
    this.copies.set(id, c);
    let total = 0;
    for (const x of this.copies.values()) total += x.data.length;
    for (const [k, x] of this.copies) {
      if (total <= this.limit || k === id) break;
      this.copies.delete(k); total -= x.data.length;
    }
    return c;
  }
}
