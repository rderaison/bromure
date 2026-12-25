import { describe, it, expect, vi, afterEach } from 'vitest';

// A 6 MB piece's base64 built in JS takes ~100 ms: off the page's thread
// (b64Worker.ts) when the engine has no Uint8Array.prototype.toBase64.

const piece = () => { const b = new Uint8Array(1 << 20); for (let i = 0; i < b.length; i++) b[i] = (i * 13) & 0xff; return b; };
const want = (b: Uint8Array) => Buffer.from(b).toString('base64');

afterEach(() => { vi.unstubAllGlobals(); vi.resetModules(); });

describe('encodePiece', () => {
  it('a large piece goes to the worker, as a copy (its bytes stay here)', async () => {
    const posted: any[] = [];
    vi.stubGlobal('Worker', class {
      onmessage: ((e: any) => void) | null = null; onerror: any = null;
      postMessage(m: any, transfer?: unknown[]) { posted.push({ m, transfer }); setTimeout(() => this.onmessage?.({ data: { id: m.id, data: want(m.bytes) } })); }
    });
    if (typeof (Uint8Array.prototype as any).toBase64 === 'function') return;   // native here: nothing to hand over
    const { encodePiece } = await import('../src/core/remote/b64');
    const b = piece();
    const r = encodePiece(b);
    expect(r).toBeInstanceOf(Promise);
    expect(await r).toBe(want(b));
    expect(posted.length).toBe(1);
    expect(posted[0].transfer).toBeUndefined();
    expect(b.length).toBe(1 << 20);
  });

  it('a worker that fails: encoded here, same bytes', async () => {
    vi.stubGlobal('Worker', class {
      onmessage: any = null; onerror: ((e: any) => void) | null = null;
      postMessage() { setTimeout(() => this.onerror?.(new Event('error'))); }
    });
    const { encodePiece } = await import('../src/core/remote/b64');
    const b = piece();
    expect(await encodePiece(b)).toBe(want(b));
  });

  it('a small piece is encoded here at once', async () => {
    const { encodePiece } = await import('../src/core/remote/b64');
    const b = new Uint8Array([1, 2, 3]);
    expect(encodePiece(b)).toBe('AQID');
  });

  it('the worker\'s own code', async () => {
    const sent: any[] = [];
    vi.stubGlobal('self', { postMessage: (m: any) => sent.push(m) });
    await import('../src/core/remote/b64Worker');
    const b = piece();
    (globalThis as any).self.onmessage({ data: { id: 7, bytes: b } });
    expect(sent).toEqual([{ id: 7, data: want(b) }]);
  });
});
