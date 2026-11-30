import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { FileExplorerModel as FileModel } from '../src/features/machines/fileModel';
import { bufferedSink, SaveTooLarge, type SaveSink } from '../src/platform';
import { SaveStreams } from '../electron/saveStreams';

// Regression (CWE-400): Save to Downloads read the whole remote file into
// memory (every 6 MiB chunk, then one more array for all of it) before the
// save — a large file exhausted the renderer. It now writes each chunk to the
// destination as it arrives.

const MiB = 1024 * 1024;
const b64 = (n: number, fill: number) => Buffer.alloc(n, fill).toString('base64');

/** A guest file of `chunks` × 6 MiB served by the file op, with what was read. */
function guestFile(chunks: number, failAt = -1) {
  const reads: number[] = [];
  const host = {
    guestFileOp: async (_p: string, op: any) => {
      const i = op.offset / (6 * MiB);
      reads.push(i);
      if (i === failAt) throw new Error('guest went away');
      return i < chunks ? { data: b64(6 * MiB, i + 1), eof: i === chunks - 1 } : { data: '', eof: true };
    },
  };
  const m = new FileModel(host as any);
  m.root = '/home/ubuntu/project'; m.profileID = 'p1';
  return { m, reads };
}

/** A sink that records, and checks the model never runs ahead of it. */
function recordingSink() {
  const got: number[] = [];
  const st = { got, closed: false, aborted: false, peakHeld: 0 };
  const sink: SaveSink = {
    async write(c) { got.push(c[0]); st.peakHeld = Math.max(st.peakHeld, c.length); },
    async close() { st.closed = true; },
    async abort() { st.aborted = true; },
  };
  return { sink, st };
}

describe('Save to Downloads streams', () => {
  it('hands each chunk to the destination as it is read, then closes it', async () => {
    const { m, reads } = guestFile(5);
    const { sink, st } = recordingSink();
    await m.saveToDownloads('big.bin', async () => sink);
    expect(st.got).toEqual([1, 2, 3, 4, 5]);
    expect(st.peakHeld).toBe(6 * MiB);
    expect(st.closed).toBe(true);
    expect(reads).toEqual([0, 1, 2, 3, 4]);
    expect(m.loadError).toBeFalsy();
  });

  it('aborts the destination when the copy fails part-way', async () => {
    const { m } = guestFile(5, 2);
    const { sink, st } = recordingSink();
    await m.saveToDownloads('big.bin', async () => sink);
    expect(st.got).toEqual([1, 2]);
    expect(st.aborted).toBe(true);
    expect(st.closed).toBe(false);
    expect(m.loadError).toContain('guest went away');
  });

  it('saves the file chosen even when the pane moves while the dialog is open', async () => {
    const paths: string[] = [], profiles: string[] = [];
    const host = {
      guestFileOp: async (p: string, op: any) => { paths.push(op.path); profiles.push(p); return { data: b64(3, 7), eof: true }; },
    };
    const m = new FileModel(host as any);
    m.root = '/home/ubuntu/project'; m.profileID = 'p1';
    const { sink, st } = recordingSink();
    await m.saveToDownloads('src/a.bin', async () => {
      m.root = '/home/ubuntu/other'; m.profileID = 'p2';   // another session picked
      return sink;
    });
    expect(paths).toEqual(['/home/ubuntu/project/src/a.bin']);
    expect(profiles).toEqual(['p1']);
    expect(st.closed).toBe(true);

    // The pane closed (no root) while the dialog was up: still saved.
    const m2 = new FileModel(host as any);
    m2.root = '/srv'; m2.profileID = 'p1';
    paths.length = 0;
    const r2 = recordingSink();
    await m2.saveToDownloads('b.txt', async () => { m2.root = null; m2.profileID = null; return r2.sink; });
    expect(paths).toEqual(['/srv/b.txt']);
    expect(r2.st.closed).toBe(true);
    expect(m2.loadError).toBeFalsy();
  });

  it('reads nothing when the user cancels the save dialog', async () => {
    const { m, reads } = guestFile(3);
    await m.saveToDownloads('big.bin', async () => null);
    expect(reads).toEqual([]);
  });

  it('a browser without a streaming save refuses past its cap instead of buffering', async () => {
    const { m, reads } = guestFile(10);
    let delivered = false;
    await m.saveToDownloads('big.bin', async name => bufferedSink(name, () => { delivered = true; }, undefined, 20 * MiB));
    expect(delivered).toBe(false);
    expect(reads).toEqual([0, 1, 2, 3]);   // stops at the chunk that crosses the cap
    expect(m.loadError).toContain('too large to save from this browser');
    await expect(bufferedSink('x', () => {}, undefined, 4).write(new Uint8Array(5))).rejects.toBeInstanceOf(SaveTooLarge);
  });
});

describe('SaveStreams (Electron main)', () => {
  const dir = () => fs.mkdtempSync(path.join(os.tmpdir(), 'bsave-'));

  it('writes chunks to a part file and renames it over the destination when done', async () => {
    const d = dir(); const dest = path.join(d, 'out.bin');
    fs.writeFileSync(dest, 'old');
    const s = new SaveStreams();
    const id = s.open(7, dest);
    await s.write(7, id, new Uint8Array([1, 2]));
    await s.write(7, id, new Uint8Array([3]));
    expect(fs.readFileSync(dest, 'utf8')).toBe('old');   // untouched until complete
    await s.close(7, id);
    expect(fs.statSync(dest).mode & 0o777).toBe(0o666 & ~process.umask());
    expect([...fs.readFileSync(dest)]).toEqual([1, 2, 3]);
    expect(fs.readdirSync(d)).toEqual(['out.bin']);
  });

  it('an aborted or released save leaves the destination as it was and no part file', async () => {
    const d = dir(); const dest = path.join(d, 'out.bin');
    fs.writeFileSync(dest, 'old');
    const s = new SaveStreams();
    const a = s.open(7, dest); await s.write(7, a, new Uint8Array([9]));
    s.abort(7, a);
    const b = s.open(8, dest); await s.write(8, b, new Uint8Array([9]));
    s.release(8);
    expect(fs.readFileSync(dest, 'utf8')).toBe('old');
    expect(fs.readdirSync(d)).toEqual(['out.bin']);
    await expect(s.write(8, b, new Uint8Array([1]))).rejects.toThrow('no such save');
  });

  it('another document cannot write to, finish or cancel a save', async () => {
    const d = dir(); const dest = path.join(d, 'out.bin');
    const s = new SaveStreams();
    const id = s.open(1, dest);
    await expect(s.write(2, id, new Uint8Array([1]))).rejects.toThrow('no such save');
    await expect(s.close(2, id)).rejects.toThrow('no such save');
    s.abort(2, id);
    await s.write(1, id, new Uint8Array([5]));
    await s.close(1, id);
    expect([...fs.readFileSync(dest)]).toEqual([5]);
  });
});

describe('openSaveSink in a browser with File System Access', () => {
  // Regression: the picker was copied out of the window and called bare —
  // Chromium throws "Illegal invocation" for a Web IDL operation without its
  // Window receiver, so every Save to Downloads failed before the dialog.
  it('calls showSaveFilePicker on the window, then streams into its writable', async () => {
    const { openSaveSink } = await import('../src/platform');
    const written: number[] = [];
    let closed = false;
    const g = globalThis as any;
    const before = g.showSaveFilePicker;
    g.showSaveFilePicker = function (this: unknown, o: { suggestedName: string }) {
      if (this !== globalThis) throw new TypeError('Illegal invocation');
      expect(o.suggestedName).toBe('big.bin');
      return Promise.resolve({
        createWritable: async () => ({
          write: async (c: Uint8Array) => { written.push(...c); },
          close: async () => { closed = true; },
          abort: async () => {},
        }),
      });
    };
    try {
      const sink = await openSaveSink('big.bin');
      expect(sink).not.toBeNull();
      await sink!.write(new Uint8Array([1, 2]));
      await sink!.close();
      expect(written).toEqual([1, 2]);
      expect(closed).toBe(true);
    } finally {
      if (before === undefined) delete g.showSaveFilePicker; else g.showSaveFilePicker = before;
    }
  });

  it('a cancelled picker is no save, not an error', async () => {
    const { openSaveSink } = await import('../src/platform');
    const g = globalThis as any;
    g.showSaveFilePicker = function (this: unknown) {
      if (this !== globalThis) throw new TypeError('Illegal invocation');
      return Promise.reject(new DOMException('The user aborted a request.', 'AbortError'));
    };
    try { expect(await openSaveSink('x')).toBeNull(); }
    finally { delete g.showSaveFilePicker; }
  });
});
