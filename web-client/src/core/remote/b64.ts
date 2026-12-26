// Base64 of an upload piece without holding the window: the engine's own
// Uint8Array.prototype.toBase64 where there is one (Chromium 140+, so the
// desktop app: one native pass, a few ms for 6 MB); elsewhere a worker
// (b64Worker.ts), since building the string in JS takes about 100 ms a piece.

const hasNative = typeof (Uint8Array.prototype as any).toBase64 === 'function';
/** Below this, the string is built here: quicker than a round trip. */
const SMALL = 256 << 10;

let worker: Worker | null | undefined;
const waiting = new Map<number, { resolve: (s: string) => void; reject: (e: unknown) => void }>();
let nextID = 0;

function encodeHere(bytes: Uint8Array): string {
  if (hasNative) return (bytes as any).toBase64();
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

function theWorker(): Worker | null {
  if (worker !== undefined) return worker;
  try {
    worker = new Worker(new URL('./b64Worker.ts', import.meta.url), { type: 'module' });
    worker.onmessage = (e: MessageEvent<{ id: number; data: string }>) => {
      const w = waiting.get(e.data.id);
      waiting.delete(e.data.id);
      w?.resolve(e.data.data);
    };
    worker.onerror = e => {
      // No worker after all (a policy refused it): here from now on.
      worker = null;
      for (const w of waiting.values()) w.reject(e);
      waiting.clear();
    };
  } catch {
    worker = null;
  }
  return worker;
}

/** The piece's base64. A large piece goes to the worker as a copy (a
 *  structured clone, ~1 ms for 6 MB), so the bytes stay here whatever
 *  happens there: a worker that fails is replaced by encoding here. */
export function encodePiece(bytes: Uint8Array): string | Promise<string> {
  if (hasNative || bytes.length < SMALL || typeof Worker === 'undefined') return encodeHere(bytes);
  const w = theWorker();
  if (!w) return encodeHere(bytes);
  return new Promise<string>((resolve, reject) => {
    const id = ++nextID;
    waiting.set(id, { resolve, reject });
    w.postMessage({ id, bytes });
  }).catch(() => encodeHere(bytes));
}
