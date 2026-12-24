import { describe, it, expect } from 'vitest';
import { BaseImageWatch, parseBaseDoc, undecided, noticeKey, diskStatus, chooserDetail, answerError, noticeTitle } from '../src/features/machines/baseImage';

const A = 'AAAAAAAA-0000-0000-0000-000000000001', B = 'bbbbbbbb-0000-0000-0000-000000000002', C = 'cccccccc-0000-0000-0000-000000000003';
const doc = () => ({
  current: '201.1',
  workspaces: [
    { id: B, name: 'beta', base: '201', state: 'older', onOlderBase: true },
    { id: A, name: 'alpha', base: null, state: 'unknown', onOlderBase: true },
    { id: C, name: 'gamma', base: '201', state: 'kept', onOlderBase: true },
    { id: 'd', name: 'delta', base: '201.1', state: 'current', onOlderBase: false },
    { id: 'e', name: 'eps', base: null, state: 'notStarted', onOlderBase: false },
  ],
});

function fakeHost(answer: (m: string, p: string, body: any) => { status: number; json: any }) {
  const listeners = new Set<() => void>();
  const calls: string[] = [];
  const host: any = {
    state: { workspaces: [{ id: A, state: 'off' }] },
    onState(l: () => void) { listeners.add(l); return () => listeners.delete(l); },
    async request(m: string, p: string, body: any, opts: any) {
      calls.push(`${m} ${p}${body ? ' ' + JSON.stringify(body) : ''}`);
      const r = answer(m, p, body);
      if (opts?.statusInto) opts.statusInto.status = r.status;
      return r.json;
    },
    push(st: any) { host.state = st; for (const l of [...listeners]) l(); },
  };
  return { host, calls };
}

describe('base-image document', () => {
  it('parses, lower-cases ids, and lists what is left to decide', () => {
    const d = parseBaseDoc(doc())!;
    expect(d.workspaces[1].id).toBe(A.toLowerCase());
    expect(undecided(d).map(r => r.name)).toEqual(['alpha', 'beta']);
    expect(parseBaseDoc({ error: 'unknown action' })).toBeNull();
    expect(undecided({ current: null, workspaces: d.workspaces })).toEqual([]);
  });

  it('says where a disk stands', () => {
    const d = parseBaseDoc(doc())!;
    const row = (n: string) => d.workspaces.find(w => w.name === n);
    expect(diskStatus(row('beta'), '201.1')).toBe('Cloned from base v201. Base v201.1 available.');
    expect(diskStatus(row('alpha'), '201.1')).toBe('Base unknown. Base v201.1 available.');
    expect(diskStatus(row('gamma'), '201.1')).toBe('Cloned from base v201. Base v201.1 available: kept on v201.');
    expect(diskStatus({ ...row('beta')!, state: 'updatesAtNextStart' }, '201.1')).toBe('Cloned from base v201. Base v201.1 available: updates at its next start.');
    expect(diskStatus(row('delta'), '201.1')).toBe('Cloned from base v201.1 (current).');
    expect(diskStatus(row('eps'), '201.1')).toBeNull();
    expect(diskStatus(undefined, '201.1')).toBeNull();
  });

  it('a running workspace updates at its next start, never now', () => {
    expect(chooserDetail(true, true)).toBe('Running · updates at its next start');
    expect(chooserDetail(false, true)).toBe('Running · keeps its current disk');
    expect(chooserDetail(true, false)).toBe('Updates at its next start');
    expect(chooserDetail(false, false)).toBe('Keeps its current disk');
    expect(chooserDetail(true, true, true)).toBe('Running · Base unknown · updates at its next start');
    expect(chooserDetail(false, false, true)).toBe('Base unknown · keeps its current disk');
  });

  it('answer errors', () => {
    expect(answerError(409, {})).toBe('No base image is on the server any more.');
    expect(answerError(404, {})).toBe('That workspace is gone.');
    expect(answerError(500, { error: 'boom' })).toBe('boom');
  });
});

describe('BaseImageWatch', () => {
  it('an older server (404) shows nothing', async () => {
    const { host } = fakeHost(() => ({ status: 404, json: { error: 'unknown action' } }));
    const w = new BaseImageWatch(host);
    await w.refresh();
    expect(w.supported).toBe(false);
    expect(w.notice()).toBeNull();
  });

  it('a 5xx or a dropped request keeps what it had', async () => {
    let fail = false;
    const { host } = fakeHost(() => { if (fail) throw new Error('down'); return { status: 200, json: doc() }; });
    const w = new BaseImageWatch(host);
    await w.refresh();
    fail = true; await w.refresh();
    expect(w.notice()?.rows.length).toBe(2);
  });

  it('shows the notice, puts it off with Later until something changes, and records each answer', async () => {
    let d: any = doc();
    const { host, calls } = fakeHost((m, p, body) => {
      if (m === 'GET') return { status: 200, json: d };
      const id = p.split('/').pop()!;
      const row = { ...d.workspaces.find((x: any) => x.id.toLowerCase() === id), state: body.update ? 'updatesAtNextStart' : 'kept' };
      return { status: 200, json: { current: d.current, workspace: row } };
    });
    const w = new BaseImageWatch(host);
    await w.refresh();
    const n = w.notice()!;
    expect(noticeTitle(n.current)).toBe('A newer base image (v201.1) is available');
    w.later();
    expect(w.notice()).toBeNull();
    // A new base brings it back.
    d = { ...doc(), current: '202' };
    await w.refresh();
    expect(w.notice()?.current).toBe('202');
    expect(await w.choose(A.toLowerCase(), true)).toBeNull();
    expect(await w.choose(B, false)).toBeNull();
    expect(calls.filter(c => c.startsWith('POST'))).toEqual([
      `POST /base-image/workspaces/${A.toLowerCase()} {"update":true}`,
      `POST /base-image/workspaces/${B} {"update":false}`,
    ]);
    expect(w.notice()).toBeNull();
    expect(noticeKey(w.doc)).toBe('');
  });

  it('a refused answer says why and reads the document again', async () => {
    const { host, calls } = fakeHost(m => (m === 'GET' ? { status: 200, json: doc() } : { status: 409, json: { error: 'no base' } }));
    const w = new BaseImageWatch(host);
    await w.refresh();
    expect(await w.choose(B, true)).toBe('No base image is on the server any more.');
    await Promise.resolve();
    expect(calls.filter(c => c.startsWith('GET')).length).toBeGreaterThanOrEqual(2);
  });

  it('reads again when a workspace starts, stops, comes or goes', async () => {
    const { host, calls } = fakeHost(() => ({ status: 200, json: doc() }));
    const w = new BaseImageWatch(host, 1e9);
    const off = w.subscribe(() => {});
    await new Promise(r => setTimeout(r, 0));
    const gets = () => calls.filter(c => c.startsWith('GET')).length;
    expect(gets()).toBe(1);
    host.push({ workspaces: [{ id: A, state: 'off' }] });   // nothing changed
    await new Promise(r => setTimeout(r, 0));
    expect(gets()).toBe(1);
    host.push({ workspaces: [{ id: A, state: 'running' }] });
    await new Promise(r => setTimeout(r, 0));
    expect(gets()).toBe(2);
    off();
  });
});
