import { describe, expect, it } from 'vitest';
import { FileExplorerModel, offlineIcon, offlineLine, offlineText } from '../src/features/machines/fileModel';

// The Files pane of a VM that's off (Memory saver): read from its disk with
// the file service's `list` and `read` (OfflineFilesTests.swift's client half).

const b64 = (s: string) => Buffer.from(s).toString('base64');
const LIST = b64('/r\x03\x02/r\x01fa.txt\0dsub\0\x03/r\n');
const flush = async () => { for (let i = 0; i < 30; i++) await Promise.resolve(); };

function setup(o: { state?: string; files?: (op: any) => any } = {}) {
  const calls = { exec: [] as string[], ops: [] as any[] };
  const ws = { id: 'w', state: o.state ?? 'off' };
  const host: any = {
    target: { id: 'h-offline' },
    state: { workspaces: [ws], vms: [] },
    guestExec: async (_: string, cmd: string) => {
      calls.exec.push(cmd);
      if (cmd.includes('status --porcelain')) return b64('\x02/r\x01 M a.txt\0');
      if (cmd.startsWith('head -c')) return b64('live text');
      return LIST;
    },
    guestFileOp: async (_: string, op: any) => {
      calls.ops.push(op);
      const f = o.files ?? (op => op.op === 'list'
        ? { offline: true, entries: op.path === '/r'
            ? [{ name: 'a.txt', dir: false, link: false, size: 3, mtime: 0 }, { name: 'sub', dir: true }, { name: '.git', dir: true }]
            : [{ name: 'deep.md', dir: false }] }
        : { offline: true, data: (op.offset ?? 0) > 0 ? '' : b64('from disk'), eof: true });
      const r = f(op);
      if (r instanceof Error) throw r;
      return r;
    },
  };
  const m = new FileExplorerModel(host);
  m.setLocation('w', '/r', null);
  return { m, calls, ws, host };
}

describe('A VM that is off', () => {
  it('is listed from its disk, .git hidden, nothing marked, nothing asked of the guest', async () => {
    const { m, calls } = setup();
    await flush();
    expect(m.rootNodes.map(n => n.name)).toEqual(['sub', 'a.txt']);
    expect(calls.ops).toEqual([{ op: 'list', path: '/r', offline: true }]);
    expect(calls.exec).toEqual([]);
    expect(m.offline).toBe('disk');
    expect(m.statuses.size).toBe(0);
    expect(m.loadError).toBeNull();
    expect(m.canReceive).toBe(true);            // a drop starts it (wake)
    expect(m.canTransfer).toBe(true);           // Save to Downloads still reads
  });
  it('lists the unfolded folders too, and a gone one only shows empty', async () => {
    const { m, calls } = setup({ files: op => op.path === '/r/gone' ? new Error('No such file') : op.path === '/r'
      ? { offline: true, entries: [{ name: 'sub', dir: true }, { name: 'gone', dir: true }] } : { offline: true, entries: [{ name: 'deep.md', dir: false }] } });
    await flush();
    m.expand(['sub', 'gone']);
    await flush();
    expect(calls.ops.map(o => o.path)).toEqual(['/r', '/r', '/r/gone', '/r/sub']);
    expect(m.rootNodes.find(n => n.name === 'sub')!.children.map(n => n.name)).toEqual(['deep.md']);
    expect(m.rootNodes.find(n => n.name === 'gone')!.children).toEqual([]);
    expect(m.loadError).toBeNull();
  });
  it('says when it wasn’t shut down cleanly', async () => {
    const { m } = setup({ files: op => ({ offline: true, unsettled: op.path === '/r', entries: [] }) });
    await flush();
    expect(m.offline).toBe('unsettled');
    expect(offlineLine('disk')).toBe('VM off: files read from its disk');
    expect(offlineLine('unsettled')).toBe('VM off: files read from its disk');
    expect([offlineIcon('disk'), offlineIcon('unsettled'), offlineIcon('suspended')]).toEqual(['power', 'exclamationmark.triangle', 'pause.circle']);
    expect(offlineText('disk')).toBe('Changed files aren\'t marked until the VM is on. Dropping a file here starts it.');
    expect(offlineText('unsettled')).toBe('The VM wasn\'t shut down cleanly: what it wrote last may be missing.');
  });
  it('previews with read (512 KB, as now)', async () => {
    const { m, calls } = setup();
    await flush();
    m.select('a.txt');
    await flush();
    expect(calls.ops.at(-1)).toEqual({ op: 'read', path: '/r/a.txt', offline: true, offset: 0, length: 512 * 1024 + 1 });
    expect(m.detail).toEqual({ kind: 'code', text: 'from disk', language: 'txt' });
    expect(m.selectionHasDiff).toBe(false);
    expect(calls.exec).toEqual([]);
  });
  it('isn’t listed again on the poll while it stays off; a refresh asked for is', async () => {
    const { m, calls } = setup();
    await flush();
    await m.pollRefresh(); await m.pollRefresh();
    expect(calls.ops.filter(o => o.op === 'list')).toHaveLength(1);
    await m.refresh();
    expect(calls.ops.filter(o => o.op === 'list')).toHaveLength(2);
  });
  it('goes back to the guest when it’s on: listed, marked, previewed there', async () => {
    const { m, calls, ws } = setup();
    await flush();
    m.select('a.txt');
    await flush();
    ws.state = 'running';
    await m.pollRefresh();
    await flush();
    expect(m.offline).toBeNull();
    expect(m.canReceive).toBe(true);
    expect(m.statuses.get('a.txt')).toBe('modified');
    expect(calls.exec.some(c => c.startsWith('head -c'))).toBe(true);
    expect(m.detail.kind === 'diff' || m.detail.kind === 'code').toBe(true);
  });
  it('on again while git is slow: the open file is read from the guest at once', async () => {
    const { m, calls, ws, host } = setup();
    await flush();
    m.select('a.txt');
    await flush();
    const exec = host.guestExec;
    host.guestExec = (w: string, cmd: string) => cmd.includes('status --porcelain') ? new Promise(() => {}) : exec(w, cmd);
    ws.state = 'running';
    void m.pollRefresh();
    await flush();
    expect(calls.exec.some(c => c.startsWith('head -c'))).toBe(true);
    expect(m.detail).toMatchObject({ kind: 'code', text: 'live text' });
  });
  it('turned off while shown: the next poll reads its disk, and the open file is shown from there', async () => {
    const { m, calls, ws } = setup({ state: 'running' });
    await flush();
    m.select('a.txt');
    await flush();
    expect(m.detailMode).toBe('diff');
    ws.state = 'off';
    await m.pollRefresh();
    await flush();
    expect(m.offline).toBe('disk');
    expect(m.statuses.size).toBe(0);
    expect(m.rootNodes.find(n => n.name === 'a.txt')!.status).toBeUndefined();
    expect(m.detailMode).toBe('preview');
    expect(calls.ops.at(-1)?.op).toBe('read');
    expect(m.detail).toMatchObject({ kind: 'code', text: 'from disk' });
  });
  it('an older server refuses: its answer shows, as today', async () => {
    const { m } = setup({ files: () => new Error('VM not running: Backend') });
    await flush();
    expect(m.loadError).toBe('VM not running: Backend');
    expect(m.offline).toBeNull();
    expect(m.rootNodes).toEqual([]);
  });
  it('suspended: read from its disk too, and says what may be missing', async () => {
    const { m, calls, ws } = setup({ state: 'suspended', files: op => op.op === 'list' ? { offline: true, unsettled: true, entries: [{ name: 'a.txt', dir: false }] } : { offline: true, data: b64('x') } });
    await flush();
    expect(calls.exec).toEqual([]);
    expect(calls.ops).toEqual([{ op: 'list', path: '/r', offline: true }]);
    expect(m.offline).toBe('suspended');           // over unsettled: its memory holds the rest
    expect(m.canReceive).toBe(true);
    expect(offlineLine('suspended')).toBe('VM suspended: files read from its disk');
    expect(offlineText('suspended')).toBe('What the VM wrote just before may be missing. Changed files aren\'t marked until it\'s on. Dropping a file here starts it.');
    await m.pollRefresh();
    expect(calls.ops).toHaveLength(1);
    // Suspended → off: read again, now as off.
    ws.state = 'off';
    await m.pollRefresh();
    expect(calls.ops).toHaveLength(2);
    expect(m.offline).toBe('unsettled');
  });
  it('downloads and images of a VM that’s down ask for its disk', async () => {
    const { m, calls } = setup();
    await flush();
    const sink = { chunks: [] as Uint8Array[], write: async (d: Uint8Array) => { sink.chunks.push(d); }, close: async () => {}, abort: async () => {} };
    await m.saveToDownloads('a.txt', async () => sink);
    const reads = calls.ops.filter(o => o.op === 'read');
    expect(reads.length).toBeGreaterThan(0);
    expect(reads.every(o => o.offline === true)).toBe(true);
  });
  it('a download from a suspended VM still asks for its disk after the pane moves on', async () => {
    let release!: () => void;
    const held = new Promise<void>(r => { release = r; });
    const { m, calls } = setup({ state: 'suspended', files: op => op.op === 'list' ? { offline: true, entries: [{ name: 'big.bin', dir: false }] } : null });
    // Two chunks: the first is held until the pane has moved.
    const host = (m as any).host;
    host.guestFileOp = async (_w: string, op: any) => {
      calls.ops.push(op);
      if (op.op === 'list') return { offline: true, entries: [{ name: 'big.bin', dir: false }] };
      if (op.offset === 0) { await held; return { data: b64('a'.repeat(10)), size: 6 * 1024 * 1024 + 10, eof: false }; }
      return { data: b64('b'), eof: true };
    };
    await flush();
    const sink = { write: async () => {}, close: async () => {}, abort: async () => {} };
    const saving = m.saveToDownloads('big.bin', async () => sink);
    await flush();
    m.setLocation(null, null, null);              // the pane closed: offline is gone
    expect(m.offline).toBeNull();
    release();
    await saving;
    const reads = calls.ops.filter(o => o.op === 'read');
    expect(reads.length).toBeGreaterThan(1);
    expect(reads.every(o => o.offline === true)).toBe(true);
  });
  it('turned off while the guest was asked: its disk in the same refresh', async () => {
    const { m, calls, ws, host } = setup({ state: 'running' });
    await flush();
    host.guestExec = async () => { ws.state = 'off'; throw new Error('VM not running'); };
    await m.refresh();
    expect(m.loadError).toBeNull();
    expect(m.offline).toBe('disk');
    expect(calls.ops.at(-1)).toEqual({ op: 'list', path: '/r', offline: true });
  });
  it('not in the state at all: asked of the guest as before', async () => {
    const u = setup();
    u.host.state = null;
    u.m.setLocation('w', '/other', null);
    await flush();
    expect(u.calls.exec.length).toBeGreaterThan(0);
  });
  it('a drop goes to the guest (waking it), never to the disk', async () => {
    const { m, calls } = setup();
    await flush();
    const [job] = m.receive([{ name: 'x.txt', isDir: false, file: new File(['x'], 'x.txt') }]);
    await job.done;
    const w = calls.ops.find(o => o.op === 'write');
    expect(w.wake).toBe(true);
    expect(w.offline).toBeUndefined();
  });
});
