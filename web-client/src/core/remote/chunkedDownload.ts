// Reading a file off a machine in chunks, several reads in flight
// (ChunkedDownload.swift).
//
// A file op is a round trip: client → server → guest and back, the chunk
// base64 in JSON at every hop. One chunk at a time, a download ran at one
// chunk per round trip (about 10 MB/s to a remote server). With `parallel`
// reads outstanding the hops of different chunks overlap.
//
// The first read learns the file's size and how much one read returns (a
// guest may cap it below what was asked). The rest of the file up to that
// size is read `parallel` chunks at a time. A file that grows meanwhile is
// read on to its end; one that shrinks fails rather than come out stitched
// together.
//
// Unlike the Mac's, this hands chunks to `write` in file order: the sinks
// here (a save's part file, the browser's save picker, an in-memory blob)
// are streams. A chunk that arrives early waits for the ones before it and
// keeps its read's slot until then, so no more than `parallel` chunks are
// ever held, whatever order they come back in.

export interface ReadChunk {
  data: Uint8Array;
  /** The file's size as the guest saw it, when it said. */
  size?: number;
  eof: boolean;
}

export class ChangedDuringDownload extends Error {
  constructor() { super('The file changed while it was being copied. Try again.'); this.name = 'ChangedDuringDownload'; }
}

/** The reads a download keeps in flight. */
export const DEFAULT_PARALLEL = 4;

export interface ChunkedDownloadOptions {
  /** The length each read asks for. */
  chunk: number;
  parallel?: number;
  read: (offset: number, length: number) => Promise<ReadChunk>;
  /** Stores the next bytes of the file (called in order, one at a time). */
  write: (data: Uint8Array) => void | Promise<void>;
  /** Bytes stored, and the file's size when known. */
  progress?: (done: number, total?: number) => void;
  /** Checked between chunks: true stops the download (it throws). */
  cancelled?: () => boolean;
}

export class DownloadCancelled extends Error {
  constructor() { super('Cancelled'); this.name = 'DownloadCancelled'; }
}

/** Read the whole file; returns the bytes read. */
export async function chunkedDownload(o: ChunkedDownloadOptions): Promise<number> {
  const { chunk, read, write } = o;
  const parallel = Math.max(1, o.parallel ?? DEFAULT_PARALLEL);
  const check = () => { if (o.cancelled?.()) throw new DownloadCancelled(); };

  const first = await read(0, chunk);
  // More than was asked for isn't a chunk of this file.
  if (first.data.length > chunk) throw new Error('The machine sent more than was asked for.');
  check();
  await write(first.data);
  let done = first.data.length;
  o.progress?.(done, first.size);
  if (first.eof || first.data.length === 0) return done;

  // The rest of the file as the guest sized it, in chunks of what one read
  // actually returns.
  const step = first.data.length;
  const size = first.size ?? done;
  // The read that ended at `size` said end-of-file: nothing past it —
  // unless another read, answered later, saw the file bigger (an append
  // between the two): then read on from `size` regardless.
  let sawEnd = false;
  let largestSize = size;
  if (size > done) {
    let next = done;
    const inFlight: { offset: number; length: number; reply: Promise<ReadChunk> }[] = [];
    const launch = () => {
      if (next >= size) return;
      const offset = next, length = Math.min(step, size - offset);
      next += length;
      const reply = read(offset, length);
      reply.catch(() => {});        // awaited in turn; one past a failure is dropped
      inFlight.push({ offset, length, reply });
    };
    for (let i = 0; i < parallel; i++) launch();
    while (inFlight.length) {
      const { offset, length, reply } = inFlight.shift()!;
      const c = await reply;
      check();
      // A short read or a smaller size: the file shrank, and the pieces
      // wouldn't make one file. (A bigger size is a file still growing:
      // read on below.)
      if (c.data.length !== length || (c.size ?? size) < size) throw new ChangedDuringDownload();
      await write(c.data);
      done += c.data.length;
      if (c.size != null) largestSize = Math.max(largestSize, c.size);
      if (offset + length === size && c.eof) sawEnd = true;
      o.progress?.(done, size);
      launch();
    }
  }

  // Past the size the first read saw: a file still growing (a log) is read
  // on to its end, one chunk at a time.
  if (largestSize > size) sawEnd = false;
  while (!sawEnd) {
    check();
    const c = await read(done, chunk);
    if (c.data.length > chunk) throw new Error('The machine sent more than was asked for.');
    if (c.data.length) {
      await write(c.data);
      done += c.data.length;
      o.progress?.(done, c.size ?? done);
    }
    if (c.eof || c.data.length === 0) break;
  }
  return done;
}

/** A file-op reply as a chunk (`{data: base64, size, eof}`). */
export function chunkFromReply(r: any, decode: (b64: string) => Uint8Array): ReadChunk {
  if (typeof r?.data !== 'string') throw new Error('The machine sent no data.');
  const data = decode(r.data);
  const size = typeof r.size === 'number' && Number.isFinite(r.size) ? r.size : undefined;
  const eof = r.eof === true || r.eof === 1 || (r.eof == null && data.length === 0);
  return { data, size, eof };
}
