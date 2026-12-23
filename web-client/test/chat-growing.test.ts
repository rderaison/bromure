import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { ChatModel, UNSEEN_POLL_MS } from '../src/features/stage/chat/model';
import { parseTranscript } from '../src/features/stage/transcript/parse';
import { setWindowSeen } from '../src/ui/seen';

// An open chat whose agent writes a line at a time: what it shows is what the
// whole file says, the rows it already had keep their objects (so only the
// new ones are drawn), a read that brought nothing draws nothing, and while
// no one can see the window it is read every 5 s, at once on its return.

beforeEach(() => { vi.useFakeTimers(); setWindowSeen(true); });
afterEach(() => { setWindowSeen(true); vi.useRealTimers(); });

const PATH = '/home/u/.claude/projects/-home-u-p/0b3f6f3e-1d0e-4d6f-9a52-6f1f6f1f6f1f.jsonl';
const at = (n: number) => new Date(Date.UTC(2026, 11, 1, 10, 0, n)).toISOString();
const user = (n: number, text: string) => JSON.stringify({ type: 'user', message: { role: 'user', content: text }, uuid: 'u' + n, timestamp: at(n), sessionId: 's' }) + '\n';
const reply = (n: number, text: string) => JSON.stringify({ type: 'assistant', message: { role: 'assistant', content: [{ type: 'text', text }] }, uuid: 'a' + n, timestamp: at(n), sessionId: 's' }) + '\n';
const asked = (n: number) => JSON.stringify({ type: 'assistant', message: { role: 'assistant', content: [{ type: 'tool_use', id: 'q' + n, name: 'AskUserQuestion', input: { questions: [{ question: 'Which colour?', header: 'Colour', multiSelect: false, options: [{ label: 'Blue', description: '' }, { label: 'Red', description: '' }] }] } }] }, uuid: 'a' + n, timestamp: at(n), sessionId: 's' }) + '\n';
const answered = (n: number, q: number) => JSON.stringify({ type: 'user', toolUseResult: { answers: { 'Which colour?': 'Blue' } }, message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'q' + q, content: 'ok' }] }, uuid: 'u' + n, timestamp: at(n), sessionId: 's' }) + '\n';

/** A guest whose transcript is `file`: it answers the floor probe and the
 *  chunk reader (TRANSCRIPT_READER_PYTHON's rules: from the known offset when
 *  the file is the known one and that offset still fits, else from the start;
 *  only up to the last whole line). */
function rig() {
  const g = { file: '', reads: 0, slow: 0 };
  const session: any = { id: 's1', profileID: 'ws1', tool: 'claude', windowIndex: 1, cwd: '/home/u/p' };
  const tab: any = { index: 1, agentStatus: 'working' };
  const host: any = {
    target: { id: 'h' }, status: 'connected',
    state: { vms: [{ id: 'ws1', tabs: [tab] }], agentSessions: [session] },
    async request() { return {}; },
    async guestExec(_w: string, cmd: string) {
      if (g.slow) await new Promise(r => setTimeout(r, g.slow));
      if (cmd.includes('#{pane_current_path}')) return '/home/u/p\n0\n\n0\n0\n';
      const m = /python3 - "\$f" '((?:[^']|'\\'')*)' (-?\d+) (\d+) (tail|earlier)/.exec(cmd);
      if (!m) return '';
      g.reads++;
      const bytes = new TextEncoder().encode(g.file);
      const size = bytes.length;
      const known = m[1], off = +m[2];
      const start = known === PATH && off >= 0 && off <= size ? off : 0;
      const end = bytes.lastIndexOf(10) + 1 > start ? bytes.lastIndexOf(10) + 1 : start;
      return `${PATH}\n\n${size}\n${start}\n${end}\n` + new TextDecoder().decode(bytes.subarray(start, end));
    },
  };
  const model = new ChatModel(host, 's1', 'live', () => session);
  return { g, tab, model };
}
const whole = (file: string) => parseTranscript(file, 'claude').items;

describe('a growing chat', () => {
  it('stopped during its pause, it stops; started again, one loop reads', async () => {
    const r = rig();
    r.g.file = user(0, 'Hello');
    r.model.start();
    await vi.advanceTimersByTimeAsync(100);
    r.model.stop();
    const reads = r.g.reads;
    await vi.advanceTimersByTimeAsync(5000);
    expect(r.g.reads).toBe(reads);
    r.model.start();
    await vi.advanceTimersByTimeAsync(4000 + 50);   // working: a read every 0.4 s
    expect(r.g.reads - reads).toBeLessThanOrEqual(11);
    expect(r.g.reads - reads).toBeGreaterThanOrEqual(9);
    r.model.stop();
  });

  it('stopped and started again during a read, one loop reads', async () => {
    const r = rig();
    r.g.file = user(0, 'Hello');
    r.g.slow = 50;
    r.model.start();
    await vi.advanceTimersByTimeAsync(10);          // the first read is under way
    r.model.stop(); r.model.start();
    const reads = r.g.reads;
    await vi.advanceTimersByTimeAsync(5000);
    // One loop: each turn is a probe and a read (50 ms each) then 0.4 s.
    expect(r.g.reads - reads).toBeLessThanOrEqual(11);
    r.model.stop();
  });

  it('shows what the whole file says; the rows it had keep their objects', async () => {
    const r = rig();
    r.g.file = user(0, 'Fix the retry') + reply(1, 'Looking.');
    r.model.start();
    await vi.advanceTimersByTimeAsync(500);
    const first = r.model.get().items;
    expect(first.map(i => i.id)).toEqual(whole(r.g.file).map(i => i.id));
    r.g.file += reply(2, 'Found it: the backoff never grows.');
    await vi.advanceTimersByTimeAsync(500);
    const next = r.model.get().items;
    expect(next).toEqual(whole(r.g.file).map(i => expect.objectContaining(i)));
    expect(next[0]).toBe(first[0]);
    expect(next[1]).toBe(first[1]);
    expect(next).toHaveLength(3);
    r.model.stop();
  });

  it('a read that brought nothing draws nothing', async () => {
    const r = rig();
    r.g.file = user(0, 'Hello') + reply(1, 'Hi.');
    r.model.start();
    await vi.advanceTimersByTimeAsync(500);
    const items = r.model.get().items;
    const reads = r.g.reads;
    const seen: unknown[] = [];
    const off = r.model.subscribe(() => seen.push(r.model.get().items));
    await vi.advanceTimersByTimeAsync(2000);
    expect(r.g.reads).toBeGreaterThan(reads + 2);
    expect(r.model.get().items).toBe(items);
    expect(seen.every(x => x === items)).toBe(true);
    off(); r.model.stop();
  });

  it('a half-written last line waits for the rest of it', async () => {
    const r = rig();
    r.g.file = user(0, 'Hello');
    r.model.start();
    await vi.advanceTimersByTimeAsync(500);
    const line = reply(1, 'Half of this, then the rest.');
    r.g.file += line.slice(0, 30);
    await vi.advanceTimersByTimeAsync(500);
    expect(r.model.get().items).toHaveLength(1);
    r.g.file += line.slice(30);
    await vi.advanceTimersByTimeAsync(500);
    expect(r.model.get().items.map(i => i.id)).toEqual(whole(r.g.file).map(i => i.id));
    r.model.stop();
  });

  it('a question answered later: that row changes, the others stay', async () => {
    const r = rig();
    r.g.file = user(0, 'Paint it') + asked(1);
    r.model.start();
    await vi.advanceTimersByTimeAsync(500);
    const before = r.model.get().items;
    const q = before.find(i => i.kind.t === 'question')!;
    expect((q.kind as any).q.answer).toBeUndefined();
    r.g.file += answered(2, 1);
    await vi.advanceTimersByTimeAsync(500);
    const after = r.model.get().items;
    const q2 = after.find(i => i.id === q.id)!;
    expect(q2).not.toBe(q);
    expect((q2.kind as any).q.answer).toBeDefined();
    expect(after[0]).toBe(before[0]);
    expect(after.map(i => i.kind)).toEqual(whole(r.g.file).map(i => i.kind));
    r.model.stop();
  });

  it('/clear, and a file rewritten shorter, show what the file says now', async () => {
    const r = rig();
    r.g.file = user(0, 'One') + reply(1, 'Two') + user(2, 'Three');
    r.model.start();
    await vi.advanceTimersByTimeAsync(500);
    expect(r.model.get().items).toHaveLength(3);
    r.g.file += user(3, '<command-name>/clear</command-name>\n<command-message>clear</command-message>\n<command-args></command-args>') + user(4, 'Fresh start');
    await vi.advanceTimersByTimeAsync(500);
    expect(r.model.get().items.map(i => i.kind)).toEqual(whole(r.g.file).map(i => i.kind));
    expect(r.model.get().items).toHaveLength(1);
    r.g.file = user(5, 'Rewritten');
    await vi.advanceTimersByTimeAsync(500);
    expect(r.model.get().items.map(i => i.kind)).toEqual(whole(r.g.file).map(i => i.kind));
    r.model.stop();
  });

  it('is read every 5 s while no one can see the window, and at once on its return', async () => {
    const r = rig();
    r.g.file = user(0, 'Hello');
    r.model.start();
    await vi.advanceTimersByTimeAsync(500);
    setWindowSeen(false);
    await vi.advanceTimersByTimeAsync(500);          // the wait under way ends
    const reads = r.g.reads;
    // (The 5 s wait began with the read just before, within the last 500 ms.)
    await vi.advanceTimersByTimeAsync(UNSEEN_POLL_MS - 600);
    expect(r.g.reads).toBe(reads);
    await vi.advanceTimersByTimeAsync(1000);
    expect(r.g.reads).toBe(reads + 1);
    r.g.file += reply(1, 'Back.');
    await vi.advanceTimersByTimeAsync(1000);
    setWindowSeen(true);
    await vi.advanceTimersByTimeAsync(10);
    expect(r.g.reads).toBe(reads + 2);
    expect(r.model.get().items).toHaveLength(2);
    r.model.stop();
  });
});
