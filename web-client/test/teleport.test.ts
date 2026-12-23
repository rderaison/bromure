import { describe, it, expect } from 'vitest';
import {
  TeleportModel, readPlan, readStatus, ranked, teleports, NO_ANSWER, NO_ANSWER_RETRYING,
  type TeleportPlan, type TeleportDestination,
} from '../src/features/teleport/teleport';
import { facts, hostID, teleportRequest } from '../src/features/teleport/TeleportWindow';
import type { AgentSession } from '../src/core/remote/types';

// TeleportTests.swift's client half: the window only shows what the host
// answers (Teleport.swift) and says what the user chose.

const A = '00000000-0000-4000-8000-00000000000A';
const B = '00000000-0000-4000-8000-00000000000B';
const C = '00000000-0000-4000-8000-00000000000C';
const RUN = '11111111-1111-4111-8111-111111111111';
const NEW = '22222222-2222-4222-8222-222222222222';

const dest = (id: string, o: Partial<TeleportDestination> = {}): TeleportDestination =>
  ({ id, name: 'W' + id.slice(-1), memoryGB: 8, running: true, busy: 0, open: 0, missing: [], ...o });
const plan = (destinations: TeleportDestination[], o: Partial<TeleportPlan> = {}): TeleportPlan =>
  ({ from: 'API', options: [{ id: 'git:x', title: 'GitHub' }, { id: 'linear', title: 'Linear' }], required: ['git:x'], checked: true, destinations, ...o });

type Call = Record<string, unknown>;
/** A host whose answers the test hands out, one call at a time. */
function host() {
  const calls: { body: Call; answer: (r: Call | null) => void }[] = [];
  const opened: string[] = [];
  const fixes: [string, string][] = [];
  const sleeps: number[] = [];
  const model = new TeleportModel('Payment retries', 'Claude Code', {
    request: body => new Promise(r => calls.push({ body, answer: r })),
    open: s => opened.push(s), settings: (w, f) => fixes.push([w, f]),
    sleep: ms => { sleeps.push(ms); return new Promise(() => {}); },
    newRun: () => RUN,
  });
  const next = async () => { for (let i = 0; i < 20 && !calls.length; i++) await Promise.resolve(); return calls.shift()!; };
  const answer = async (r: object | null) => { const c = await next(); c.answer(r as Call | null); await flush(); return c.body; };
  return { model, calls, opened, fixes, sleeps, next, answer };
}
const flush = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };

describe('The wire, read as the Mac reads it', () => {
  it('takes a whole plan, and nothing less', () => {
    const p = plan([dest(A.toLowerCase(), { issue: 'Choose a model for Claude Code' })]);
    const read = readPlan(JSON.parse(JSON.stringify(p)))!;
    expect(read.destinations[0].id).toBe(A);      // uuidString: upper case
    expect(read.destinations[0].issue).toBe('Choose a model for Claude Code');
    expect(readPlan({ ...p, destinations: [{ ...dest(A), issue: null }] })!.destinations[0].issue).toBeUndefined();
    expect(readPlan({ ...p, checked: 'yes' })).toBeNull();
    expect(readPlan({ ...p, destinations: [{ ...dest(A), id: 'not-a-uuid' }] })).toBeNull();
    expect(readPlan({ ...p, destinations: [{ ...dest(A), memoryGB: 7.5 }] })).toBeNull();
    const { missing: _, ...noMissing } = dest(A);
    expect(readPlan({ ...p, destinations: [noMissing] })).toBeNull();
    expect(readPlan({ error: 'no such session' })).toBeNull();
  });
  it('takes a status with its optional parts', () => {
    expect(readStatus({ run: RUN, to: A, phase: 'copying', percent: 62 })).toEqual({ run: RUN, to: A, phase: 'copying', percent: 62 });
    expect(readStatus({ run: RUN, to: A, phase: 'done', percent: 100, session: NEW.toLowerCase() })!.session).toBe(NEW);
    expect(readStatus({ run: RUN, to: A, phase: 'failed', percent: 0, why: 'x', required: ['linear'] })!.required).toEqual(['linear']);
    expect(readStatus({ run: RUN, to: A, phase: 'exploded', percent: 0 })).toBeNull();
    expect(readStatus({ run: RUN, to: A, phase: 'done' })).toBeNull();
    expect(readStatus({ error: 'unknown run' })).toBeNull();
  });
});

describe('Where to', () => {
  it('ranks the ready ones, the best first, ties by id', () => {
    const list = [dest(C, { memoryGB: 16 }), dest(B, { memoryGB: 16 }), dest(A, { memoryGB: 64, running: false }),
                  dest('00000000-0000-4000-8000-00000000000D', { memoryGB: 64, issue: 'x' }), dest('00000000-0000-4000-8000-00000000000E', { busy: 1, memoryGB: 32 })];
    // A: 32 + 0; B, C: 16 + 8; E: 32 + 8 - 16.
    expect(ranked(list).map(d => d.id.slice(-1))).toEqual(['A', 'B', 'C', 'E']);
  });
  it('names a session or workspace as /state spells it', () => {
    expect(hostID(['abc-def', NEW.toLowerCase()], NEW)).toBe(NEW.toLowerCase());
    expect(hostID([NEW], NEW)).toBe(NEW);
    expect(hostID(undefined, NEW)).toBe(NEW);
  });
  it('says what each is like', () => {
    expect(facts(dest(A, { memoryGB: 16, open: 2 }))).toBe('16 GB · Awake · 2 open');
    expect(facts(dest(A, { running: false, busy: 1, open: 3 }))).toBe('8 GB · Will wake up · 1 working');
  });
  it('offers Teleport only where the Mac does', () => {
    const s = { id: 's', profileID: 'w', title: 'T', tool: 'claude' } as unknown as AgentSession;
    const st = { teleport: true, workspaces: [{ id: 'w' }, { id: 'm', hostKind: 'agent-host' }] };
    expect(teleports(st, s)).toBe(true);
    expect(teleports({ ...st, teleport: undefined }, s)).toBe(false);
    expect(teleports(st, { ...s, profileID: 'm' } as AgentSession)).toBe(false);
    expect(teleports(st, { ...s, role: 'switchboard' } as AgentSession)).toBe(false);
    expect(teleports(st, { ...s, archivedAt: '2026-12-20T10:00:00Z' } as unknown as AgentSession)).toBe(false);
  });
});

describe('The plan', () => {
  it('first: what it needs, and the one place to go picked', async () => {
    const h = host();
    void h.model.load();
    expect(await h.answer(plan([dest(A)], { required: ['linear'], checked: false }))).toEqual({ op: 'plan' });
    expect([...h.model.get().required]).toEqual(['linear']);
    expect(h.model.get().picked).toBe(A);
    expect(h.model.get().note).toBeNull();
    // Two places: the user chooses.
    const g = host();
    void g.model.load();
    await g.answer(plan([dest(A), dest(B)]));
    expect(g.model.get().picked).toBeNull();
    expect(g.model.best).toBe(A);
    // One ready place among others: no "Best fit" to point out.
    const o = host();
    void o.model.load();
    await o.answer(plan([dest(A), dest(B, { issue: 'x' })]));
    expect(o.model.best).toBeNull();
  });

  it('no answer at first says so; later ones keep quiet', async () => {
    const h = host();
    void h.model.load();
    await h.answer(null);
    expect(h.model.get().note).toBe(NO_ANSWER_RETRYING);
    void h.model.load();
    await h.answer({ error: 'no such session' });
    expect(h.model.get().note).toBe('no such session');
    void h.model.load();
    await h.answer(plan([dest(A), dest(B)]));
    void h.model.load();
    expect(await h.answer(null)).toEqual({ op: 'plan', required: ['git:x'] });
    expect(h.model.get().note).toBeNull();
  });

  it('a plan whose `required` changed on the way is not taken', async () => {
    const h = host();
    void h.model.load();
    await h.answer(plan([dest(A), dest(B)]));
    void h.model.load();                       // asked with git:x
    const stale = await h.next();
    h.model.need('linear', true);              // asks again, with both
    stale.answer(plan([dest(A, { missing: [{ id: 'git:x', title: 'GitHub', copies: true }] }), dest(B)]) as unknown as Call);
    await flush();
    expect(h.model.get().plan!.destinations[0].missing).toEqual([]);
    expect(await h.answer(plan([dest(A), dest(B, { issue: 'x' })], { required: ['git:x', 'linear'] }))).toEqual({ op: 'plan', required: ['git:x', 'linear'] });
    expect(h.model.get().plan!.destinations[1].issue).toBe('x');
  });

  it('opened again mid-copy, it shows the copy under way, and follows it', async () => {
    const going = { run: RUN, to: A, phase: 'copying', percent: 40 };
    expect(readPlan({ ...plan([dest(A)]), going })!.going).toEqual(going);
    expect(readPlan({ ...plan([dest(A)]), going: { ...going, percent: 'x' } })).toBeNull();
    expect(readPlan({ ...plan([dest(A)]), going: { ...going, phase: 'exploded' } })).toBeNull();
    expect(readPlan({ ...plan([dest(A)]), going: null })!.going).toBeUndefined();
    const h = host();
    h.model.follow();
    await h.answer({ ...plan([dest(A), dest(B)]), going });
    expect(h.model.get().status).toEqual(going);
    expect(h.model.running).toBe(true);
    expect(h.sleeps).toEqual([700]);
    // Its own transfer comes first.
    const g = host();
    void g.model.load();
    await g.answer(plan([dest(A), dest(B)]));
    g.model.pick(A);
    void g.model.start();
    await g.answer({ run: RUN, to: A, phase: 'copying', percent: 5 });
    void g.model.load();
    await g.answer({ ...plan([dest(A), dest(B)]), going: { ...going, run: NEW, percent: 90 } });
    expect(g.model.get().status).toMatchObject({ run: RUN, percent: 5 });
  });

  it('a pick that is no longer ready is dropped', async () => {
    const h = host();
    void h.model.load();
    await h.answer(plan([dest(A), dest(B)]));
    h.model.pick(B);
    expect(h.model.destination?.id).toBe(B);
    void h.model.load();
    await h.answer(plan([dest(A), dest(B, { missing: [{ id: 'git:x', title: 'GitHub', copies: false }] })]));
    expect(h.model.get().picked).toBeNull();
    expect(h.model.destination).toBeUndefined();
  });

  it('is asked again every 5 s, every 2 s until there is one, and stops with the window', async () => {
    const h = host();
    const stop = h.model.follow();
    await h.answer(null);
    expect(h.sleeps).toEqual([2000]);
    stop();
    const g = host();
    g.model.follow();
    await g.answer(plan([dest(A), dest(B)]));
    expect(g.sleeps).toEqual([5000]);
  });
});

describe('Copying credentials, and the conversation', () => {
  it('copies, reads the plan again, and picks the place once ready', async () => {
    const h = host();
    void h.model.load();
    const need = [{ id: 'git:x', title: 'GitHub', copies: true }];
    await h.answer(plan([dest(A), dest(B, { missing: need })]));
    const b = h.model.get().plan!.destinations[1];
    void h.model.copy(need[0], b);
    expect(await h.answer({ ok: true })).toEqual({ op: 'copy', to: B, item: 'git:x', from: 'API', name: 'WB', title: 'GitHub' });
    await h.answer(plan([dest(A), dest(B)]));
    expect(h.model.get().picked).toBe(B);
    void h.model.copy(need[0], b);
    await h.answer({ error: 'Keychain locked' });
    await h.answer(plan([dest(A), dest(B)]));
    expect(h.model.get().note).toBe('Keychain locked');
  });

  it('adds the recent conversation to the first message', async () => {
    const h = host();
    h.model.setHandoff('Finish it.');
    void h.model.addContext();
    expect(h.model.get().reading).toBe(true);
    expect(await h.answer({ context: 'User: hi' })).toEqual({ op: 'context' });
    expect(h.model.get().handoff).toBe('Finish it.\n\nPrior conversation for context:\nUser: hi');
    expect(h.model.get().reading).toBe(false);
    void h.model.addContext();
    await h.answer(null);
    expect(h.model.get().note).toBe(NO_ANSWER);
  });
});

describe('The transfer', () => {
  async function ready() {
    const h = host();
    void h.model.load();
    await h.answer(plan([dest(A), dest(B)], { checked: false }));
    h.model.pick(A);
    h.model.setHandoff('Go on.');
    return h;
  }

  it('starts once with the same run, however often it is sent', async () => {
    const h = await ready();
    const sleeps: number[] = [];
    (h.model as any).sleep = async (ms: number) => { sleeps.push(ms); };
    void h.model.start();
    expect(h.model.get().status).toMatchObject({ run: RUN, to: A, phase: 'waking' });
    const first = await h.answer(null);
    expect(first).toEqual({ op: 'start', run: RUN, to: A, required: ['git:x'], checked: false, message: 'Go on.' });
    expect(await h.answer(null)).toEqual(first);
    expect(await h.answer(null)).toEqual(first);
    expect(sleeps).toEqual([1000, 1000, 1000]);
    expect(h.model.get().status).toBeNull();
    expect(h.model.get().note).toBe(NO_ANSWER);
    await h.answer(plan([dest(A), dest(B)]));     // read again after a failure
  });

  it('"unknown run" while waking is not a failure; later it is', async () => {
    const h = await ready();
    void h.model.start();
    const start = await h.next();                 // still on its way
    const stop = h.model.follow();
    await h.answer({ error: 'unknown run' });
    expect(h.model.get().status?.phase).toBe('waking');
    expect(h.sleeps.at(-1)).toBe(700);
    stop();
    start.answer({ run: RUN, to: A, phase: 'copying', percent: 10 });
    await flush();
    expect(h.model.running).toBe(true);
    h.model.follow();
    await h.answer({ error: 'unknown run' });
    expect(h.model.get().status).toBeNull();
    expect(h.model.get().note).toBe('unknown run');
  });

  it('an answer that comes after the run ended is not taken', async () => {
    const h = await ready();
    void h.model.start();
    const start = await h.next();
    h.model.follow();
    await h.answer({ error: 'session gone' });     // the run fails meanwhile
    expect(h.model.get().note).toBe('session gone');
    start.answer({ run: RUN, to: A, phase: 'copying', percent: 5 });
    await flush();
    expect(h.model.get().status).toBeNull();
    expect(h.model.get().note).toBe('session gone');
  });

  it('a failure says why, and what it turned out to need is asked next time', async () => {
    const h = await ready();
    void h.model.start();
    await h.answer({ run: RUN, to: A, phase: 'failed', percent: 0, why: 'Linear is needed there', required: ['linear'] });
    expect(h.model.get().status).toBeNull();
    expect(h.model.get().note).toBe('Linear is needed there');
    expect([...h.model.get().required].sort()).toEqual(['git:x', 'linear']);
    await h.answer(plan([dest(A), dest(B)], { required: ['git:x', 'linear'] }));
    void h.model.start();
    expect(await h.answer({ run: RUN, to: A, phase: 'copying', percent: 1 })).toMatchObject({ required: ['git:x', 'linear'], checked: true });
  });

  it('done: the new session is shown, once', async () => {
    const h = await ready();
    void h.model.start();
    await h.answer({ run: RUN, to: A, phase: 'copying', percent: 62 });
    expect(h.model.get().status?.percent).toBe(62);
    void h.model.start();                         // already under way: nothing
    expect(h.calls).toHaveLength(0);
    h.model.follow();
    expect(await h.answer({ run: RUN, to: A, phase: 'done', percent: 100, session: NEW })).toEqual({ op: 'status', run: RUN });
    expect(h.opened).toEqual([NEW]);
    expect(h.model.running).toBe(false);
  });

  it('a destination that is not ready cannot be started', async () => {
    const h = host();
    void h.model.load();
    await h.answer(plan([dest(A, { issue: 'x' }), dest(B)]));
    h.model.pick(A);
    void h.model.start();
    await flush();
    expect(h.calls).toHaveLength(0);
    expect(h.model.get().status).toBeNull();
  });

  it('a refusal from the host is its sentence, not "no answer"', async () => {
    // RemoteHost.request: the host's {error} comes with HTTP 400, which only
    // `allowError` hands back instead of throwing.
    const fake = (status: number, json: unknown, lost = false) => ({
      request: async (_m: string, path: string, body: unknown, o: { allowError?: boolean } = {}) => {
        expect(path).toBe('/agent-sessions/S%201/teleport');
        expect(body).toEqual({ op: 'plan' });
        if (lost) throw new Error('connection lost');
        if (!o.allowError && status >= 300) throw new Error('HTTP ' + status);
        return json;
      },
    }) as any;
    expect(await teleportRequest(fake(400, { error: 'This session can’t be teleported.' }), 'S 1', { op: 'plan' }))
      .toEqual({ error: 'This session can’t be teleported.' });
    expect(await teleportRequest(fake(200, { ok: true }), 'S 1', { op: 'plan' })).toEqual({ ok: true });
    expect(await teleportRequest(fake(502, null), 'S 1', { op: 'plan' })).toEqual({});
    expect(await teleportRequest(fake(0, null, true), 'S 1', { op: 'plan' })).toBeNull();
    // Through the model: the sentence, and a start refused is not sent again.
    const sent: Call[] = [];
    const refusing = { request: async (_m: string, _p: string, body: Call, o: { allowError?: boolean } = {}) => {
      sent.push(body);
      if (body.op === 'plan' && sent.length === 1) return plan([dest(A), dest(B)]);
      if (!o.allowError) throw new Error('HTTP 400');
      return { error: body.op === 'start' ? 'This session can’t be teleported.' : 'Keychain locked' };
    } } as any;
    const m = new TeleportModel('T', 'Claude Code', {
      request: b => teleportRequest(refusing, 'S', b), open: () => {}, settings: () => {},
      sleep: async () => {}, newRun: () => RUN,
    });
    await m.load();
    m.pick(A);
    await m.start();
    expect(sent.filter(b => b.op === 'start')).toHaveLength(1);
    expect(m.get().note).toBe('This session can’t be teleported.');
    expect(m.get().status).toBeNull();
    await m.copy({ id: 'git:x', title: 'GitHub', copies: true }, m.get().plan!.destinations[1]);
    expect(m.get().note).toBe('Keychain locked');
  });

  it('Models… and Settings… open that workspace', () => {
    const h = host();
    h.model.settings(A, 'models');
    h.model.settings(B, 'credentials');
    expect(h.fixes).toEqual([[A, 'models'], [B, 'credentials']]);
  });
});
