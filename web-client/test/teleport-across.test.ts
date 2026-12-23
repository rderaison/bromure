import { describe, it, expect, beforeEach } from 'vitest';
import {
  TeleportModel, readPlan, readPack, readDestinations, teleports, placeKey, NO_ANSWER,
  type TeleportPlan, type TeleportDestination, type TeleportServer,
} from '../src/features/teleport/teleport';
import { crossings, startCrossing, didntAnswer, type CrossingStart } from '../src/features/teleport/crossing';
import { missingText, otherServers, hostRoute, teleportRequest } from '../src/features/teleport/TeleportWindow';
import type { AgentSession } from '../src/core/remote/types';

// TeleportTests.swift's crossing half: a session's package carried by this
// client to a workspace of another server it has open, and an attached
// machine's session sent (teleportAcross).

const A = '00000000-0000-4000-8000-00000000000A';
const B = '00000000-0000-4000-8000-00000000000B';
const X = '00000000-0000-4000-8000-0000000000F1';
const RUN = '11111111-1111-4111-8111-111111111111';
const NEW = '22222222-2222-4222-8222-222222222222';
const SESSION = '33333333-3333-4333-8333-333333333333';

const dest = (id: string, o: Partial<TeleportDestination> = {}): TeleportDestination =>
  ({ id, name: 'W' + id.slice(-1), memoryGB: 8, running: true, busy: 0, open: 0, missing: [], ...o });
const gitNeed = { kind: 'git', host: 'github.com', name: 'octocat' };
const plan = (destinations: TeleportDestination[], o: Partial<TeleportPlan> = {}): TeleportPlan =>
  ({ from: 'API', options: [{ id: 'git:x', title: 'GitHub', need: gitNeed as any }, { id: 'linear', title: 'Linear' }],
     required: ['git:x'], checked: true, destinations, tool: 'claude', ...o });
const flush = async () => { for (let i = 0; i < 40; i++) await Promise.resolve(); };

beforeEach(() => { crossings.clear(); });

describe('The wire, as the Mac reads it', () => {
  it('a credential says what another server looks for; a bad one fails the plan', () => {
    const p = readPlan(JSON.parse(JSON.stringify(plan([dest(A)]))))!;
    expect(p.options[0]).toEqual({ id: 'git:x', title: 'GitHub', need: gitNeed });
    expect(p.options[1]).toEqual({ id: 'linear', title: 'Linear' });
    expect(p.tool).toBe('claude');
    const all = { kind: 'database', host: 'db', name: 'n', variables: ['A'], hosts: ['h'], paths: ['/p'], engine: 'postgres', port: 5432 };
    expect(readPlan({ ...plan([]), options: [{ id: 'd', title: 'DB', need: all }] })!.options[0].need).toEqual(all);
    expect(readPlan({ ...plan([]), options: [{ id: 'd', title: 'DB', need: { kind: 'ftp' } }] })).toBeNull();
    expect(readPlan({ ...plan([]), options: [{ id: 'd', title: 'DB', need: { kind: 'git', port: '22' } }] })).toBeNull();
    expect(readPlan({ ...plan([]), options: [{ id: 'd', title: 'DB', need: null }] })!.options[0]).toEqual({ id: 'd', title: 'DB' });
    expect(readPlan({ ...plan([]), tool: undefined })!.tool).toBeUndefined();
    expect(readPlan({ ...plan([]), tool: 3 })).toBeNull();
  });
  it('“none”: nothing there, and nothing to copy', () => {
    const p = readPlan({ ...plan([dest(A, { missing: [{ id: 'git:x', title: 'GitHub', copies: false, none: true }] })]) })!;
    expect(p.destinations[0].missing[0].none).toBe(true);
    expect(missingText(p.destinations[0].missing[0])).toBe('No GitHub credentials');
    expect(missingText({ id: 'g', title: 'GitHub', copies: true })).toBe('No GitHub credentials');
    expect(missingText({ id: 'g', title: 'GitHub', copies: false })).toBe('Different GitHub credentials');
    expect(readPlan({ ...plan([dest(A, { missing: [{ id: 'g', title: 'G', copies: false, none: 'yes' } as any] })]) })).toBeNull();
  });
  it('a pack and another server’s destinations', () => {
    expect(readPack({ phase: 'packed', size: 10, sha256: 'ab' })).toEqual({ phase: 'packed', size: 10, sha256: 'ab' });
    expect(readPack({ phase: 'failed', size: 0, sha256: '', why: 'w', required: ['linear'] })!.required).toEqual(['linear']);
    expect(readPack({ phase: 'packed', sha256: 'ab' })).toBeNull();          // Codable: defaults still required
    expect(readPack({ phase: 'boxed', size: 0, sha256: '' })).toBeNull();
    expect(readDestinations({ destinations: [dest(A.toLowerCase())] })![0].id).toBe(A);
    expect(readDestinations({ error: 'x' })).toBeNull();
  });
});

describe('Teleport… on an attached machine', () => {
  const s = { id: 's', profileID: 'm', title: 'T', tool: 'claude' } as unknown as AgentSession;
  const st = { teleport: true, workspaces: [{ id: 'm', hostKind: 'agent-host' }] };
  it('only on a host that takes one', () => {
    expect(teleports(st, s)).toBe(false);
    expect(teleports({ ...st, teleportAcross: true }, s)).toBe(true);
    expect(teleports({ ...st, teleportAcross: 'yes' }, s)).toBe(false);
    expect(teleports({ ...st, teleport: false, teleportAcross: true }, s)).toBe(false);
  });
});

// ── another server, as the window's model sees it ──

type Call = { body: Record<string, unknown>; answer: (r: Record<string, unknown> | null) => void };
function rig(servers: TeleportServer[]) {
  const calls: Call[] = [];
  const opened: string[] = [];
  const model = new TeleportModel('Payment retries', 'Claude Code', {
    request: body => new Promise(r => calls.push({ body, answer: r })),
    open: s => opened.push(s), settings: () => {},
    session: SESSION, others: () => servers,
    sleep: () => new Promise(() => {}), newRun: () => RUN,
  });
  const answer = async (r: object | null) => {
    for (let i = 0; i < 40 && !calls.length; i++) await Promise.resolve();
    const c = calls.shift()!; c.answer(r as any); await flush(); return c.body;
  };
  /** The window opening: its first plan asked. */
  const open = () => { void model.load(); };
  return { model, calls, opened, answer, open };
}
function server(id: string, name: string, answers: (body: Record<string, unknown>) => Record<string, unknown> | null) {
  const asked: { run: string; body: Record<string, unknown> }[] = [];
  const opened: string[] = [];
  const s: TeleportServer = {
    id, name, open: x => opened.push(x), settings: () => {},
    request: async (run, body) => { asked.push({ run, body }); return answers(body); },
  };
  return { s, asked, opened };
}

describe('Another server’s workspaces', () => {
  it('are listed under its name, asked with the agent and what it needs', async () => {
    const build = server('b', 'Build server', () => ({ destinations: [dest(X)] }));
    const empty = server('e', 'Empty', () => ({ destinations: [] }));
    const h = rig([build.s, empty.s]);
    h.open();
    await h.answer(plan([dest(A)]));
    expect(build.asked[0].body).toEqual({ op: 'destinations', tool: 'claude', needs: [{ id: 'git:x', title: 'GitHub', need: gitNeed }] });
    expect(h.model.get().away.map(a => [a.server.name, a.destinations.map(d => d.id)])).toEqual([['Build server', [X]]]);
    // One place of its own, but others elsewhere: nothing picked for the user.
    expect(h.model.get().picked).toBeNull();
    h.model.pick(placeKey('b', X));
    expect(h.model.destination?.id).toBe(X);
    expect(h.model.server?.name).toBe('Build server');
    expect(h.model.best).toBeNull();
  });
  it('a host that can’t send across (no tool) asks none; one place of its own is picked', async () => {
    const build = server('b', 'Build server', () => ({ destinations: [dest(X)] }));
    const h = rig([build.s]);
    h.open();
    await h.answer({ ...plan([dest(A)]), tool: undefined });
    expect(build.asked).toHaveLength(0);
    expect(h.model.get().picked).toBe(A);
  });
  it('a server gone from the list is dropped, and its pick', async () => {
    const build = server('b', 'Build server', () => ({ destinations: [dest(X)] }));
    const servers = [build.s];
    const h = rig(servers);
    h.open();
    await h.answer(plan([dest(A), dest(B)]));
    h.model.pick(placeKey('b', X));
    servers.length = 0;
    void h.model.load();
    await h.answer(plan([dest(A), dest(B)]));
    expect(h.model.get().away).toEqual([]);
    expect(h.model.get().picked).toBeNull();
  });
  it('Teleport there carries it across; the window shows it, and its end opens it there', async () => {
    const build = fakeOther();
    const h = rig([build.s]);
    h.open();
    await h.answer(plan([dest(A)]));
    h.model.pick(placeKey('b', X));
    await h.model.start();
    expect(h.model.crosses).toBe(true);
    expect(h.model.goingTo).toBe('W1');
    expect(h.model.get().status?.phase).toBe('waking');
    // The session's host packs; blocks go across.
    await h.answer({ phase: 'packed', size: 4, sha256: 'h' });
    await h.answer({ data: 'QUJDRA==' });
    await h.answer({ ok: true });                           // drop, at the end
    const c = crossings.get(SESSION)!;
    expect(c.status.phase).toBe('done');
    expect(build.asked.map(a => a.body.op)).toEqual(['destinations', 'arrive', 'put', 'install']);
    expect(build.asked.slice(1).every(a => a.run === RUN)).toBe(true);
    expect(build.asked[1].body).toMatchObject({ to: X, tool: 'claude', title: 'Payment retries', needs: [{ id: 'git:x' }] });
    // The window's next look: over, so it's forgotten and the new session shown.
    await (h.model as any).followRun();
    expect(build.opened).toEqual([NEW]);
    expect(crossings.has(SESSION)).toBe(false);
  });
});

/** Another server that takes a package: waking once, then everything at once. */
function fakeOther() {
  let got = 0;
  return server('b', 'Build server', body => {
    switch (body.op) {
      case 'destinations': return { destinations: [dest(X)] };
      case 'arrive': return { run: RUN, to: X, phase: 'copying', percent: 0 };
      case 'put': got = (body.offset as number) + 4; return { received: got };
      case 'install': return { run: RUN, to: X, phase: 'done', percent: 100, session: NEW };
      default: return { ok: true };
    }
  });
}

// ── the crossing itself ──

function crossing(o: { source: (b: Record<string, unknown>) => Record<string, unknown> | null; there: (b: Record<string, unknown>) => Record<string, unknown> | null; patienceMs?: number }) {
  const src: string[] = [], dst: string[] = [];
  let clock = 0;
  const start: CrossingStart = {
    source: async b => { src.push(b.op as string); return o.source(b); },
    server: { id: 'b', name: 'B', open: () => {}, settings: () => {}, request: async (_r, b) => { dst.push(b.op as string); return o.there(b); } },
    to: dest(X), tool: 'claude', needs: [], required: ['git:x'], checked: true, title: 'T', message: 'm', run: RUN,
    patienceMs: o.patienceMs, sleep: async ms => { clock += ms; }, now: () => clock,
  };
  const c = startCrossing(SESSION, start);
  return { c, src, dst, done: async () => { for (let i = 0; i < 400 && (c.status.phase !== 'done' && c.status.phase !== 'failed'); i++) await flush(); } };
}

describe('The crossing', () => {
  it('asks again after a lost answer, and a block whose write is still going on', async () => {
    let lose = 2, packs = 0, puts = 0;
    const x = crossing({
      source: b => {
        if (b.op === 'pack') { packs++; return packs < 2 ? { phase: 'waking', size: 0, sha256: '' } : { phase: 'packed', size: 8, sha256: 'h' }; }
        if (b.op === 'block') return lose-- > 0 ? null : { data: 'x' };
        return { ok: true };
      },
      there: b => {
        if (b.op === 'arrive') return { run: RUN, to: X, phase: 'waking', percent: 0 };
        if (b.op === 'put') { puts++; return { received: puts === 1 ? 0 : (b.offset as number) + 4 }; }   // first: still being written
        if (b.op === 'status') return { run: RUN, to: X, phase: puts ? 'done' : 'copying', percent: 0, session: NEW };
        if (b.op === 'install') return { run: RUN, to: X, phase: 'copying', percent: 100 };
        return { ok: true };
      },
    });
    await x.done();
    expect(x.c.status.phase).toBe('done');
    expect(x.c.status.session).toBe(NEW);
    expect(x.c.status.percent).toBe(100);
    expect(x.src.filter(o => o === 'block')).toHaveLength(5);    // 2 lost, then 3 (one written twice)
    expect(x.dst.filter(o => o === 'put')).toHaveLength(3);
    expect(x.src.at(-1)).toBe('drop');
  });
  it('a refusal ends it, and both sides drop the run', async () => {
    const x = crossing({ source: () => ({ ok: true }), there: b => b.op === 'arrive' ? { error: 'That server can’t take this session. Update Bromure there.' } : { ok: true } });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: 'That server can’t take this session. Update Bromure there.' });
    expect(x.src).toEqual(['drop']);
    expect(x.dst).toEqual(['arrive', 'drop']);
  });
  it('a pack that found more needed says what', async () => {
    const x = crossing({
      source: b => b.op === 'pack' ? { phase: 'failed', size: 0, sha256: '', why: 'needs Linear', required: ['linear'] } : { ok: true },
      there: () => ({ run: RUN, to: X, phase: 'waking', percent: 0 }),
    });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: 'needs Linear', required: ['linear'] });
  });
  it('a server that stays silent past the patience: no answer', async () => {
    const x = crossing({ source: () => ({ ok: true }), there: () => null, patienceMs: 5000 });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: NO_ANSWER });
    expect(x.dst.filter(o => o === 'arrive').length).toBeGreaterThanOrEqual(5);
  });
  it('a received offset out of range stops it', async () => {
    const x = crossing({
      source: b => b.op === 'pack' ? { phase: 'packed', size: 4, sha256: 'h' } : b.op === 'block' ? { data: 'x' } : { ok: true },
      there: b => b.op === 'put' ? { received: 99 } : { run: RUN, to: X, phase: 'copying', percent: 0 },
    });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: 'Interrupted writing repository.' });
  });
  it('given up while it was installed: done all the same, as drop says', async () => {
    let gone = false;
    const x = crossing({
      source: b => b.op === 'pack' ? { phase: 'packed', size: 4, sha256: 'h' } : b.op === 'block' ? { data: 'x' } : { ok: true },
      there: b => {
        if (b.op === 'put') return { received: 4 };
        if (b.op === 'install') { gone = true; return null; }
        if (b.op === 'drop') return { ok: true, run: RUN, to: X, phase: 'done', percent: 100, session: NEW };
        return gone ? null : { run: RUN, to: X, phase: 'copying', percent: 0 };
      },
      patienceMs: 3000,
    });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'done', session: NEW });
    expect(x.c.status.why).toBeUndefined();
  });
  it('given up while it was installed, and drop unanswered: it may have started there', async () => {
    const x = crossing({
      source: b => b.op === 'pack' ? { phase: 'packed', size: 4, sha256: 'h' } : b.op === 'block' ? { data: 'x' } : { ok: true },
      there: b => b.op === 'put' ? { received: 4 } : b.op === 'arrive' ? { run: RUN, to: X, phase: 'copying', percent: 0 } : null,
      patienceMs: 3000,
    });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: didntAnswer('B') });
  });
  it('refused at the install, drop answered: the refusal, not the warning', async () => {
    const x = crossing({
      source: b => b.op === 'pack' ? { phase: 'packed', size: 4, sha256: 'h' } : b.op === 'block' ? { data: 'x' } : { ok: true },
      there: b => b.op === 'put' ? { received: 4 } : b.op === 'install' ? { error: 'Checksum mismatch.' }
        : b.op === 'drop' ? { ok: true, run: RUN, to: X, phase: 'failed', percent: 0, why: 'It was stopped.' }
        : { run: RUN, to: X, phase: 'copying', percent: 0 },
    });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: 'Checksum mismatch.' });
  });
  it('given up before the install, drop unanswered: the step’s own reason', async () => {
    const x = crossing({ source: () => ({ ok: true }), there: () => null, patienceMs: 3000 });
    await x.done();
    expect(x.c.status.why).toBe(NO_ANSWER);
  });
  it('drop answering a run not done: failed, with the reason', async () => {
    const x = crossing({
      source: () => ({ ok: true }),
      there: b => b.op === 'arrive' ? { error: 'Too many sessions are being teleported at once. Try again in a moment.' }
        : { ok: true, run: RUN, to: X, phase: 'failed', percent: 0, why: 'It was stopped.' },
    });
    await x.done();
    expect(x.c.status).toMatchObject({ phase: 'failed', why: 'Too many sessions are being teleported at once. Try again in a moment.' });
  });
  it('one at a time per session: a second start is the one under way', () => {
    const a = crossing({ source: () => null, there: () => null });
    const again = startCrossing(SESSION, {} as CrossingStart);
    expect(again).toBe(a.c);
  });
});

describe('The servers it offers', () => {
  const h = (id: string, o: { status?: string; across?: boolean; peer?: string } = {}) => ({
    target: { id, name: id.toUpperCase(), ...(o.peer ? { peerDeviceID: o.peer } : {}) },
    status: o.status ?? 'connected', state: { teleportAcross: o.across ?? true, agentSessions: [] },
    refreshSoon() {}, request: async () => ({}),
  }) as any;
  it('the others open and connected that take a session', () => {
    const me = h('me');
    const all = [me, h('a'), h('b', { status: 'reconnecting' }), h('c', { across: false }), h('d')];
    expect(otherServers(me, all).map(s => s.name)).toEqual(['A', 'D']);
  });
  it('a server’s window is where its route says', () => {
    expect(hostRoute(h('saved one'))).toBe('#/host/saved%20one');
    expect(hostRoute(h('p', { peer: 'dev-1' }))).toBe('#/peer/dev-1');
  });
});

describe('A block of a repository', () => {
  it('gets the time it takes; other calls the usual', async () => {
    const seen: unknown[] = [];
    const host = { request: async (_m: string, _p: string, _b: unknown, o: unknown) => { seen.push(o); return {}; } } as any;
    await teleportRequest(host, RUN, { op: 'block', run: RUN, offset: 0 });
    await teleportRequest(host, RUN, { op: 'put', run: RUN, offset: 0, data: '' });
    await teleportRequest(host, RUN, { op: 'status', run: RUN });
    expect(seen).toEqual([{ allowError: true, timeoutMs: 90_000 }, { allowError: true, timeoutMs: 90_000 }, { allowError: true }]);
  });
});
