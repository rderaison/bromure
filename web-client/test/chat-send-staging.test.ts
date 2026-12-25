import { describe, it, expect } from 'vitest';
import { ChatModel, notStagedText } from '../src/features/stage/chat/model';

// Finding CWE-390: a file that couldn't be copied into the workspace was
// dropped from the message and the prompt typed anyway.

function file(name: string, body: string, broken = false): File {
  const f = new File([body], name, { type: 'text/plain' });
  // Read a slice at a time: the slice is what fails.
  if (broken) Object.defineProperty(f, 'slice', { value: () => ({ arrayBuffer: () => Promise.reject(new Error('gone')) }) });
  return f;
}

function rig(working: boolean, failMkdir = false) {
  const typed: string[] = [], removed: string[] = [], written: string[] = [];
  const session: any = { id: 's1', profileID: 'ws1', tool: 'claude', windowIndex: 1 };
  const host: any = {
    target: { id: 'h' },
    state: { vms: [{ id: 'ws1', tabs: [{ index: 1, agentStatus: working ? 'working' : 'idle' }] }], agentSessions: [session] },
    async guestFileOp(_ws: string, op: any) { if (failMkdir && op.op === 'mkdir') throw new Error('no'); if (op.op === 'remove') removed.push(op.path); if (op.op === 'write') written.push(op.path); return { ok: true }; },
    async request(_m: string, path: string, body: any) {
      if (path.endsWith('/type')) { typed.push(body.text); return { typeRoute: true, output: 'BROMURE_TYPE_OK' }; }
      return {};
    },
    async guestExec() { return ''; },
  };
  const m = new ChatModel(host, 's1', 'live', () => session);
  if (working) (m as any).setWorking(true);
  return { m, typed, removed, written };
}

describe('a send whose file could not be copied', () => {
  it('types nothing, says which file, and leaves no echo (agent idle)', async () => {
    const { m, typed, removed, written } = rig(false);
    const r = await m.send('read the spec', [file('ok.txt', 'a'), file('spec.pdf', 'b', true)]);
    expect(r).toEqual({ notStaged: ['spec.pdf'], reason: 'gone' });
    expect(typed).toEqual([]);
    expect(m.get().sending).toBe(false);
    expect(m.get().working).toBe(false);
    expect(m.get().items).toEqual([]);
    expect(m.get().held).toEqual([]);
    // A copy that did go over is removed (two go at a time: the failure
    // may stop the other before it wrote anything).
    expect(written.every(p => removed.includes(p))).toBe(true);
  });

  it('types nothing and leaves no strip row (agent busy: its own queue)', async () => {
    const { m, typed } = rig(true);
    const r = await m.send('', [file('spec.pdf', 'b', true)]);
    expect(r).toEqual({ notStaged: ['spec.pdf'], reason: 'gone' });
    expect(typed).toEqual([]);
    expect(m.get().held).toEqual([]);
    expect(m.get().sending).toBe(false);
  });

  it('names every file when the drop folder itself fails', async () => {
    const { m, typed } = rig(false, true);
    expect(await m.send('x', [file('a.txt', 'a'), file('b.txt', 'b')])).toEqual({ notStaged: ['a.txt', 'b.txt'], reason: 'no' });
    expect(typed).toEqual([]);
  });

  it('still sends when every file is copied', async () => {
    const { m, typed } = rig(false);
    expect(await m.send('look', [file('ok.txt', 'a')])).toBe(true);
    expect(typed).toHaveLength(1);
    expect(typed[0]).toMatch(/^look \S*ok\.txt$/);
  });

  it('says which', () => {
    expect(notStagedText(['a.pdf'])).toBe('Not sent: “a.pdf” couldn\'t be copied to the workspace. Send again, or remove it.');
    expect(notStagedText(['a', 'b'])).toContain('remove them');
  });
});
