// A read view lasts until the next append. Keep a single complete SSH
// packet zero-copy and grow geometrically for fragmented responses.
export class ReceiveBuffer {
  private storage: Uint8Array = new Uint8Array(0);
  private used = 0;

  append(chunk: Uint8Array): Uint8Array {
    if (!this.used) {
      this.storage = chunk;
      this.used = chunk.length;
      return chunk;
    }
    const size = this.used + chunk.length;
    if (size > this.storage.length) {
      const next = new Uint8Array(Math.max(size, this.storage.length * 2));
      next.set(this.storage.subarray(0, this.used));
      this.storage = next;
    }
    this.storage.set(chunk, this.used);
    this.used = size;
    return this.storage.subarray(0, size);
  }

  consume(count: number) {
    // Never overwrite borrowed SSH data. Detach any partial next frame.
    if (!count) return;
    this.storage = this.storage.slice(count, this.used);
    this.used -= count;
  }
}
