// Base64 for upload pieces, off the page's thread (b64.ts): an engine
// without Uint8Array.prototype.toBase64 builds the string itself, about
// 100 ms for a 6 MB piece, which would stall the window at every piece.

self.onmessage = (e: MessageEvent<{ id: number; bytes: Uint8Array }>) => {
  const { id, bytes } = e.data;
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  (self as unknown as Worker).postMessage({ id, data: btoa(s) });
};

export {};
