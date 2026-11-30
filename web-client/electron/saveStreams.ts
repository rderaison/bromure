// Streaming saves (Save to Downloads, CWE-400): the renderer writes a remote
// file chunk by chunk as it arrives instead of buffering it whole. Each save
// fills a hidden part file beside the destination the user picked; only a
// finished one is renamed over it — a failed or abandoned save leaves the
// destination as it was. A save belongs to the document that opened it:
// another can't write to it, and a reload or a closed window drops it.

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

interface Save { owner: number; part: string; dest: string; fd: number }

export class SaveStreams {
  private saves = new Map<number, Save>();
  private next = 1;

  /** A new save to `dest` (the path the user chose). */
  open(owner: number, dest: string): number {
    const part = path.join(path.dirname(dest), `.${path.basename(dest)}.${crypto.randomBytes(6).toString('hex')}.part`);
    const fd = fs.openSync(part, 'wx', 0o600);
    const id = this.next++;
    this.saves.set(id, { owner, part, dest, fd });
    return id;
  }

  private mine(owner: number, id: number): Save {
    const s = this.saves.get(id);
    if (!s || s.owner !== owner) throw new Error('no such save');
    return s;
  }

  async write(owner: number, id: number, data: Uint8Array) {
    const s = this.mine(owner, id);
    let at = 0;
    while (at < data.length) {
      at += await new Promise<number>((res, rej) =>
        fs.write(s.fd, data, at, data.length - at, null, (err, n) => (err ? rej(err) : res(n))));
    }
  }

  /** Done: the part file becomes the destination, with the mode a new file
   *  gets (it was owner-only while it filled). Off the main thread's back:
   *  the flush of a large file is awaited, not blocking. */
  async close(owner: number, id: number) {
    const s = this.mine(owner, id);
    this.saves.delete(id);
    try {
      await new Promise<void>((res, rej) => fs.fsync(s.fd, e => (e ? rej(e) : res())));
      await fs.promises.chmod(s.part, 0o666 & ~process.umask());
    } catch (e) {
      try { fs.closeSync(s.fd); } catch {}
      try { fs.unlinkSync(s.part); } catch {}
      throw e;
    }
    try {
      fs.closeSync(s.fd);
      await fs.promises.rename(s.part, s.dest);
    } catch (e) {
      try { fs.unlinkSync(s.part); } catch {}
      throw e;
    }
  }

  /** Given up: the part file goes, the destination is untouched. */
  abort(owner: number, id: number) {
    const s = this.saves.get(id);
    if (!s || s.owner !== owner) return;
    this.drop(id, s);
  }

  /** Every save of a document that's gone (reload, closed window). */
  release(owner: number) {
    for (const [id, s] of [...this.saves]) if (s.owner === owner) this.drop(id, s);
  }

  private drop(id: number, s: Save) {
    this.saves.delete(id);
    try { fs.closeSync(s.fd); } catch {}
    try { fs.unlinkSync(s.part); } catch {}
  }
}
