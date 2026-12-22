import { describe, expect, it } from 'vitest';
import { deflateRawSync } from 'node:zlib';
import { applySync, sha256, TranscriptCopies } from './transcriptSync';

const enc = (s: string) => new TextEncoder().encode(s);
const dec = (b: Uint8Array) => new TextDecoder().decode(b);
const z = (s: string) => deflateRawSync(enc(s)).toString('base64');

/** A server holding `text`, answering as TranscriptSync.reply does. */
function server(text: () => string) {
  const sent: any[] = [];
  return { sent, request: async (b: any) => {
    sent.push(b);
    const all = enc(text());
    let from = 0;
    if (b.sum && b.end <= all.length && await sha256(all.slice(b.start, b.end)) === b.sum) from = b.end;
    else if (b.page) from = Math.max(0, all.length - b.page);
    const rest = dec(all.slice(from));
    return { transcriptSync: true, size: all.length, from, ...(rest ? { z: z(rest) } : {}) };
  } };
}

describe('conversation sync', () => {
  it('gets a page, then only what was added', async () => {
    let text = 'one\ntwo\n';
    const s = server(() => text), c = new TranscriptCopies();
    expect(dec((await c.read('a', s.request, 4))!.data)).toBe('two\n');
    text += 'three\n';
    const r = await c.read('a', s.request, 4);
    expect([r!.start, dec(r!.data)]).toEqual([4, 'two\nthree\n']);
    expect(s.sent[1]).toMatchObject({ start: 4, end: 8 });
  });
  it('reads it all when all is asked for, and anew when it was rewritten', async () => {
    let text = 'one\ntwo\n';
    const s = server(() => text), c = new TranscriptCopies();
    await c.read('a', s.request, 4);
    expect(dec((await c.read('a', s.request))!.data)).toBe(text);
    text = 'ONE\ntwo\nthree\n';
    expect(dec((await c.read('a', s.request))!.data)).toBe(text);
  });
  it('one read at a time, and a failed one does not block the next', async () => {
    const s = server(() => 'x\n'), c = new TranscriptCopies();
    const bad = c.read('a', async () => { throw new Error('gone'); });
    const good = c.read('a', s.request);
    await expect(bad).rejects.toThrow('gone');
    expect(dec((await good)!.data)).toBe('x\n');
  });
  it('an older server, and an answer that makes no sense', async () => {
    let now = 1000;
    const c = new TranscriptCopies(undefined, () => now), s = server(() => 'x\n');
    expect(await c.read('a', async () => ({ error: 'Not found' }))).toBeUndefined();
    expect(await c.read('b', s.request)).toBeUndefined();
    expect(s.sent).toHaveLength(0);
    now += 60_001;   // updated meanwhile
    expect(dec((await c.read('b', s.request))!.data)).toBe('x\n');
    // A refusal from the route itself says nothing about the next one.
    expect(await c.read('c', async () => ({ error: 'Bad session id', transcriptSync: true }))).toBeNull();
    expect(dec((await c.read('d', s.request))!.data)).toBe('x\n');
    expect(await applySync({ size: 9, from: 0, z: z('x') }, null)).toBeNull();
    expect(await applySync({ size: 1, from: 2 }, null)).toBeNull();
  });
});
