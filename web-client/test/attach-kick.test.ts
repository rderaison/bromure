import { describe, it, expect, vi, afterEach } from 'vitest';

describe('a terminal waiting out its backoff', () => {
  afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });
  it('dials at once when the network is back', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('document', { hidden: false, addEventListener() {}, removeEventListener() {} });
    vi.stubGlobal('window', { addEventListener() {}, removeEventListener() {} });
    const { AttachSession } = await import('../src/features/terminal/attach');
    let dials = 0;
    const host: any = { openStream: async () => { dials++; throw new Error('offline'); } };
    const s = new AttachSession(host, { vmID: 'v', windowIndex: 0 }, { data() {}, phase() {} });
    s.start(80, 24);
    await vi.advanceTimersByTimeAsync(40_000);
    const before = dials;
    s.kick();
    await vi.advanceTimersByTimeAsync(10);
    expect(dials).toBe(before + 1);
    // One pump still, not two.
    s.kick(); s.close();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(dials).toBeLessThanOrEqual(before + 2);
  });
});
