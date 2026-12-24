import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { chunkedDownload, chunkFromReply, ChangedDuringDownload, type ReadChunk } from '../src/core/remote/chunkedDownload';
import { FileExplorerModel as FileModel } from '../src/features/machines/fileModel';
import { DragFiles, dragFileName, localFileName } from '../electron/dragFiles';
import type { SaveSink, DragOutBridge } from '../src/platform';

// Regression: a download read one chunk per round trip (client → server →
// guest and back, base64 at every hop), about 10 MB/s to a remote server.
// It now keeps 4 reads in flight (ChunkedDownload.swift). And a file in the
// Files pane can be dragged out of the desktop app, not only saved.

const sleep = (ms: number) => new Promise(r => setTimeout(r, ms));

/** A guest file served by `read`, with what was asked and the peak reads
 *  in flight. `cap` limits what one read returns; `latency` delays each. */
function guest(content: Uint8Array, o: { cap?: number; latency?: number; sizeless?: boolean } = {}) {
  let file = content;
  const st = { reads: [] as { offset: number; length: number }[], inFlight: 0, peak: 0 };
  const read = async (offset: number, length: number): Promise<ReadChunk> => {
    st.reads.push({ offset, length });
    st.inFlight++; st.peak = Math.max(st.peak, st.inFlight);
    // Later chunks answer sooner: the out-of-order case.
    await sleep((o.latency ?? 0) + (offset % 3));
    st.inFlight--;
    const n = Math.min(length, o.cap ?? Infinity);
    const data = file.slice(offset, offset + n);
    return { data, size: o.sizeless ? undefined : file.length, eof: offset + data.length >= file.length };
  };
  return { read, st, set: (f: Uint8Array) => { file = f; } };
}

const bytes = (n: number) => { const b = new Uint8Array(n); for (let i = 0; i < n; i++) b[i] = (i * 31 + (i >> 8)) & 0xff; return b; };

async function download(g: ReturnType<typeof guest>, chunk: number, parallel = 4) {
  const parts: Uint8Array[] = [];
  const n = await chunkedDownload({ chunk, parallel, read: g.read, write: d => { parts.push(d); } });
  const out = new Uint8Array(parts.reduce((a, p) => a + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return { n, out };
}

describe('chunked download', () => {
  it('reads byte for byte with 4 reads in flight, written in order', async () => {
    const src = bytes(1000 * 37 + 11);
    const g = guest(src);
    const { n, out } = await download(g, 1000);
    expect(n).toBe(src.length);
    expect(out).toEqual(src);
    expect(g.st.peak).toBe(4);
    // Every offset read once, the last chunk ending at the size: no read past it.
    expect(g.st.reads.length).toBe(38);
  });

  it('is faster than one chunk per round trip under latency', async () => {
    const src = bytes(1000 * 16);
    const t0 = Date.now(); await download(guest(src, { latency: 25 }), 1000, 1); const serial = Date.now() - t0;
    const t1 = Date.now(); const { out } = await download(guest(src, { latency: 25 }), 1000, 4); const parallel = Date.now() - t1;
    expect(out).toEqual(src);
    expect(parallel * 2).toBeLessThan(serial);
  });

  it('steps by what a capped guest returns', async () => {
    const src = bytes(10_000);
    const g = guest(src, { cap: 700 });
    const { out } = await download(g, 4096);
    expect(out).toEqual(src);
    expect(g.st.reads.slice(1).every(r => r.length <= 700)).toBe(true);
  });

  it('handles small and empty files in one read', async () => {
    for (const len of [0, 1, 999]) {
      const src = bytes(len);
      const g = guest(src);
      const { out } = await download(g, 1000);
      expect(out).toEqual(src);
      expect(g.st.reads.length).toBe(1);
    }
  });

  it('reads on to the end of a file that grows while it is read', async () => {
    const src = bytes(5000);
    const g = guest(src);
    const grown = bytes(7300);
    const read = g.read;
    let first = true;
    const { out } = await download({ ...g, read: async (off: number, len: number) => { const r = await read(off, len); if (first) { first = false; g.set(grown); } return r; } } as any, 1000);
    expect(out).toEqual(grown);
  });

  // Finding (CWE-362): the read ending at the first size answered "eof"
  // before an append; an earlier read, answered after it, saw the file
  // bigger, and the download stopped without the appended bytes.
  it('reads an append any read saw, even when the last chunk said end-of-file first', async () => {
    let file = bytes(4000);
    const read = async (offset: number, length: number): Promise<ReadChunk> => {
      // The read at 1000 answers last, after the file grew; the one at
      // 3000 (the end) answers first, before it did.
      await sleep(offset === 1000 ? 50 : 0);
      if (offset === 1000) { const g = new Uint8Array(4700); g.set(file); g.fill(0xab, 4000); file = g; }
      const data = file.slice(offset, offset + length);
      return { data, size: file.length, eof: offset + data.length >= file.length };
    };
    const parts: Uint8Array[] = [];
    await chunkedDownload({ chunk: 1000, parallel: 4, read, write: d => { parts.push(d); } });
    const got = Buffer.concat(parts);
    expect(got.length).toBe(4700);
    expect(got.equals(Buffer.from(file))).toBe(true);
  });

  it('fails on a file that shrinks while it is read', async () => {
    const g = guest(bytes(5000));
    const read = g.read;
    let first = true;
    await expect(download({ ...g, read: async (off: number, len: number) => { const r = await read(off, len); if (first) { first = false; g.set(bytes(2500)); } return r; } } as any, 1000))
      .rejects.toBeInstanceOf(ChangedDuringDownload);
  });

  it('refuses a first chunk bigger than asked for', async () => {
    await expect(chunkedDownload({ chunk: 10, read: async () => ({ data: new Uint8Array(11), size: 11, eof: true }), write: () => {} }))
      .rejects.toThrow(/more than was asked/);
  });

  it('reads one chunk at a time from a guest that sends no size', async () => {
    const src = bytes(4500);
    const g = guest(src, { sizeless: true });
    const { out } = await download(g, 1000);
    expect(out).toEqual(src);
    expect(g.st.peak).toBe(1);
  });

  it('parses a file-op reply', () => {
    const dec = (s: string) => new Uint8Array(Buffer.from(s, 'base64'));
    expect(chunkFromReply({ data: 'AAE=', size: 9, eof: 0 }, dec)).toEqual({ data: new Uint8Array([0, 1]), size: 9, eof: false });
    expect(chunkFromReply({ data: '' }, dec).eof).toBe(true);
    expect(() => chunkFromReply({}, dec)).toThrow();
  });
});

/** A FileModel over a guest file of `content` (the file op, 6 MiB chunks). */
function model(content: Uint8Array) {
  let peak = 0, inFlight = 0;
  const host = {
    guestFileOp: async (_p: string, op: any) => {
      inFlight++; peak = Math.max(peak, inFlight);
      await sleep(op.offset ? 5 : 1);
      inFlight--;
      const data = content.slice(op.offset, op.offset + op.length);
      return { data: Buffer.from(data).toString('base64'), size: content.length, eof: op.offset + data.length >= content.length };
    },
  };
  const m = new FileModel(host as any);
  m.root = '/home/ubuntu/project'; m.profileID = 'p1';
  return { m, peak: () => peak };
}

describe('Save to Downloads reads in parallel', () => {
  it('saves the file whole with 4 reads in flight', async () => {
    const MiB = 1024 * 1024;
    const src = bytes(6 * MiB * 5 + 123);
    const { m, peak } = model(src);
    const got: Uint8Array[] = [];
    const sink: SaveSink = { async write(c) { got.push(c); }, async close() {}, async abort() {} };
    await m.saveToDownloads('big.bin', async () => sink);
    expect(m.loadError).toBeFalsy();
    expect(Buffer.concat(got).equals(Buffer.from(src))).toBe(true);
    expect(peak()).toBe(4);
  });
});

describe('drag out of the Files pane', () => {
  function bridge(owner = 1) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'drag-test-'));
    const drags = new DragFiles(root);
    const started: string[] = [];
    const b: DragOutBridge = {
      open: async n => drags.open(owner, n),
      write: (id, d) => drags.write(owner, id, d),
      close: id => drags.close(owner, id),
      abort: async id => drags.abort(owner, id),
      start: async id => { started.push(drags.started(owner, id)); },
    };
    return { b, drags, started, root };
  }

  it('downloads the file into a private copy and drags that', async () => {
    const src = bytes(200_000);
    const { m } = model(src);
    const { b, started, drags, root } = bridge();
    await m.dragOut('sub/report.pdf', b, () => false);
    expect(m.loadError).toBeFalsy();
    expect(started.length).toBe(1);
    expect(path.basename(started[0])).toBe('report.pdf');
    expect(fs.readFileSync(started[0]).equals(Buffer.from(src))).toBe(true);
    expect((fs.statSync(path.dirname(started[0])).mode & 0o077)).toBe(0);
    drags.clear();
    expect(fs.existsSync(started[0])).toBe(false);
    fs.rmSync(root, { recursive: true, force: true });
  });

  it('starts no drag, and keeps no copy, once the button was let go', async () => {
    const { m } = model(bytes(1000));
    const { b, started, root } = bridge();
    await m.dragOut('a.txt', b, () => true);
    expect(started).toEqual([]);
    expect(m.loadError).toMatch(/let go/);
    expect(fs.readdirSync(root)).toEqual([]);
    fs.rmSync(root, { recursive: true, force: true });
  });

  it('drops a document\'s copies when it goes, and a crashed run\'s at launch', async () => {
    const { m } = model(bytes(10));
    const { b, started, drags, root } = bridge(7);
    await m.dragOut('a.txt', b, () => false);
    drags.release(7);
    expect(fs.existsSync(started[0])).toBe(false);
    fs.mkdirSync(path.join(root, 'bromure-drag-old'));
    new DragFiles(root).sweep();
    expect(fs.readdirSync(root)).toEqual([]);
    fs.rmSync(root, { recursive: true, force: true });
  });

  it('sweeps crashed-run copies only in the primary instance', () => {
    const main = fs.readFileSync(path.join(__dirname, '..', 'electron', 'main.ts'), 'utf8');
    const ready = main.slice(main.indexOf('app.whenReady().then('));
    const guard = ready.indexOf('if (!PRIMARY) return;');
    expect(guard).toBeGreaterThan(-1);
    expect(ready.indexOf('drags.sweep()')).toBeGreaterThan(guard);
    expect(ready).toMatch(/if \(!SHOT\) drags\.sweep\(\)/);
  });

  it('never names a copy outside its folder', () => {
    expect(dragFileName('../../etc/passwd')).toBe('passwd');
    expect(dragFileName('a\\..\\b.txt')).toBe('b.txt');
    expect(dragFileName('..')).toBeNull();
    expect(dragFileName('')).toBeNull();
    // Names the guest stores and Windows can't (a VM that's off is read from its disk as it is).
    expect(dragFileName('notes:v2.txt', 'win32')).toBe('notes_v2.txt');      // not the stream "v2.txt" of "notes"
    expect(dragFileName('notes:v2.txt', 'darwin')).toBe('notes:v2.txt');
    expect(dragFileName('draft.', 'win32')).toBe('draft');
    expect(dragFileName('...', 'win32')).toBe('_');
    expect(dragFileName('CON', 'win32')).toBe('_CON');
    expect(dragFileName('con.txt', 'win32')).toBe('_con.txt');
    expect(dragFileName('Lpt1 .log', 'win32')).toBe('_Lpt1 .log');
    expect(dragFileName('console.txt', 'win32')).toBe('console.txt');
    expect(dragFileName('a<b>|?*".md', 'win32')).toBe('a_b_____.md');
    expect(dragFileName('dir\\there', 'linux')).toBe('there');
    expect(localFileName('x\u0001y', 'win32')).toBe('x_y');
    expect(localFileName('a'.repeat(300) + '.txt', 'win32')).toBe('a'.repeat(251) + '.txt');
    expect(localFileName('CON', 'linux')).toBe('CON');
  });
});
