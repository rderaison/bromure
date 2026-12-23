import { describe, it, expect } from 'vitest';
import { execFileSync, spawnSync } from 'node:child_process';
import { cpSync, mkdtempSync, readFileSync, rmSync, readdirSync, statSync, utimesSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { SUBAGENT_READER_PYTHON } from '../src/features/stage/chat/subagentReader';
import {
  SUBAGENT_READER_NAME, SubagentsModel, currentSubagents, did, doing, duration, newSubagent, nowDoing, outcome,
  parseSubagents, subagentCommand, subagentFrom, subagentTree, type Subagent,
} from '../src/features/stage/chat/subagents';
import { category } from '../src/features/stage/chat/rows';
import { subtitle, trunksAt, compact } from '../src/features/stage/chat/SubagentsPanel';
import type { TranscriptItem } from '../src/features/stage/transcript/types';

const ROOT = join(__dirname, '..', '..');
const FIXTURES = join(ROOT, 'Tests/Fixtures/subagents');
const AGENTS = ['claude', 'codex', 'grok', 'kimi', 'omp', 'hermes', 'muse'];
const AT = 1_797_760_800; // 2026-12-20T10:00:00Z, when the recorded sessions began

const has = (tool: string) => spawnSync('/bin/sh', ['-c', `command -v ${tool}`]).status === 0;
const PY = has('python3');
const SQLITE = has('sqlite3');

describe('The reader is the Mac\'s', () => {
  it('byte for byte, so both clients share one file', () => {
    const swift = readFileSync(join(ROOT, 'Sources/AgentCoding/Subagents.swift'), 'utf8');
    // Swift's rule for a raw multi-line literal: the closing delimiter's
    // indentation comes off every line; nothing is escaped.
    const m = swift.match(/static let python = #"""\n([\s\S]*?)\n([ \t]*)"""#/);
    expect(m).toBeTruthy();
    const text = m![1].split('\n').map(l => l.startsWith(m![2]) ? l.slice(m![2].length) : l.trim()).join('\n');
    expect(SUBAGENT_READER_PYTHON).toBe(text);
    let h = 0xcbf29ce484222325n;
    for (const b of Buffer.from(text, 'utf8')) h = ((h ^ BigInt(b)) * 0x100000001b3n) & 0xffffffffffffffffn;
    expect(SUBAGENT_READER_NAME).toBe(`bromure-subagents-${h.toString(16)}.py`);
  });
});

/** A home holding one agent's recorded session. */
function home(agent: string): { home: string; transcript: string } {
  const h = mkdtempSync(join(tmpdir(), 'subagents-'));
  cpSync(join(FIXTURES, agent), h, { recursive: true });
  if (agent === 'hermes') execFileSync('/bin/bash', ['-c', 'cd "$HOME/.hermes" && sqlite3 state.db < state.sql'], { env: { HOME: h, PATH: process.env.PATH } });
  const when = AT + 50;
  const walk = (d: string) => {
    for (const n of readdirSync(d)) {
      const p = join(d, n);
      if (statSync(p).isDirectory()) walk(p);
      utimesSync(p, when, when);
    }
  };
  walk(h);
  const paths = JSON.parse(readFileSync(join(FIXTURES, 'transcripts.json'), 'utf8'));
  return { home: h, transcript: h + '/' + paths[agent] };
}

const run = (cmd: string, h: string) =>
  spawnSync('/bin/bash', ['-c', cmd], { env: { HOME: h, PATH: '/usr/bin:/bin:/usr/sbin:/usr/local/bin:/opt/homebrew/bin' }, encoding: 'utf8' }).stdout;

function answer(agent: string, h: { home: string; transcript: string }, held: Subagent[] = [], started = AT, now = AT + 110): Subagent[] {
  const at = ` ${now * 1000}`;
  const first = run(subagentCommand(agent, h.transcript, started, held, false)! + at, h.home);
  let r = parseSubagents(first, held);
  if (r.t === 'send') r = parseSubagents(run(subagentCommand(agent, h.transcript, started, held, true)! + at, h.home), held);
  return r.t === 'agents' ? r.agents : [];
}

describe.skipIf(!PY)('Every agent\'s own records tell the same story', () => {
  for (const agent of AGENTS) {
    it.skipIf(agent === 'hermes' && !SQLITE)(agent, () => {
      const h = home(agent);
      try {
        // The first ask finds no script and asks for it.
        expect(run(subagentCommand(agent, h.transcript, AT, [], false)!, h.home).trim()).toBe('send');
        const list = answer(agent, h);
        const golden = JSON.parse(readFileSync(join(FIXTURES, agent, 'expected.json'), 'utf8'));
        const want = (golden.agents as unknown[]).map(subagentFrom);
        expect(list.map(a => ({ ...a, sum: '' }))).toEqual(want);

        const mapped = list.find(a => a.title.startsWith('Map'))!;
        expect(mapped.state).toBe('done');
        expect(list.some(a => a.state === 'running' && a.steps[a.steps.length - 1]?.running)).toBe(true);

        // Asked again, it sends only what changed, and the list is the same.
        const again = run(subagentCommand(agent, h.transcript, AT, list, false)! + ` ${(AT + 110) * 1000}`, h.home);
        expect(again).toContain('"same"');
        expect(again).not.toContain('"title"');
        expect(answer(agent, h, list)).toEqual(list);

        // An agent that quit leaves none at work.
        const later = answer(agent, h, [], AT + 500, AT + 600);
        expect(later.length).toBeGreaterThan(0);
        expect(later.some(a => a.state === 'running')).toBe(false);
        expect(later.some(a => a.state === 'stopped')).toBe(true);
      } finally {
        rmSync(h.home, { recursive: true, force: true });
      }
    });
  }
});

describe('What the machine says is taken with care', () => {
  it('as the Mac takes it', () => {
    expect(subagentFrom({ title: 'no id' })).toBeNull();
    const a = subagentFrom({ id: 'x', state: 'exploded', start: -5, end: 1e300, tokens: -1, calls: 1e300, steps: 'none' })!;
    expect(a.state).toBe('stopped');
    expect(a.start).toBeUndefined();
    expect(a.end).toBeUndefined();
    expect(a.tokens).toBe(0);
    expect(a.calls).toBe(1e12);
    expect(a.steps).toEqual([]);
    expect(subagentFrom({ id: 'x', steps: [{ n: 'Read' }, 'junk'] })!.steps).toEqual([]);
    expect(subagentFrom({ id: 'x', steps: [{ n: 'Bash', d: 'x', h: null, r: 1 }] })!.steps[0])
      .toEqual({ tool: 'Bash', detail: 'x', worded: true, running: true, failed: false });
    const p = { ...newSubagent('p', ''), parent: 'q' }, q = { ...newSubagent('q', ''), parent: 'p' };
    expect(subagentTree([p, q])).toHaveLength(2);
    expect(parseSubagents('bash: python3: not found', []).t).toBe('nothing');
    expect(parseSubagents('{"agents":[{"id":"a"},3]}', []).t).toBe('nothing');
    expect(subagentCommand('claude', "/x'; rm y", 0, [], false)).toContain("'/x'\\''; rm y'");
    expect(subagentCommand('other', '/x', 0, [], false)).toBeNull();
    // A held id with a comma would split the list: it's asked for in full.
    const comma = { ...newSubagent('a,b', 'T'), sum: '1' };
    expect(subagentCommand('claude', '/x', 0, [comma, { ...newSubagent('c', 'T'), sum: '2' }], false)!.endsWith(" 'c=2'")).toBe(true);
  });

  it('a "same" stands for what is held, and for nothing else', () => {
    const held = [{ ...newSubagent('a', 'Held'), sum: '9' }];
    const r = parseSubagents('{"v":1,"now":5000,"agents":[{"id":"a","same":1},{"id":"z","same":1},{"id":"b","title":"New"}]}', held);
    expect(r.t === 'agents' && r.agents.map(a => a.title)).toEqual(['Held', 'New']);
    expect(r.t === 'agents' && r.agents[0]).toBe(held[0]);
    expect(r.t === 'agents' && r.now).toBe(5000);
  });
});

describe('The tree', () => {
  const t = (id: string, parent = '', state: Subagent['state'] = 'running') => ({ ...newSubagent(id, id), parent, state });
  it('hangs each under the one that started it, three levels at most', () => {
    const rows = subagentTree([t('a'), t('b'), t('c', 'b'), t('d', 'c'), t('e', 'd'), t('g', 'e'), t('f')]);
    expect(rows.map(r => r.agent.id + r.depth)).toEqual(['a0', 'b0', 'c1', 'd2', 'e3', 'g3', 'f0']);
  });
  it('a trunk past a row wears the colour of what comes next on it', () => {
    const rows = subagentTree([t('a', '', 'done'), t('b', '', 'running'), t('c', 'b', 'done'), t('d', '', 'failed')]);
    expect(trunksAt(rows, 0)).toEqual(['running']);
    expect(trunksAt(rows, 1)).toEqual(['failed']);
    // c: level 0 goes on to d (failed), its own level ends there.
    expect(trunksAt(rows, 2)).toEqual(['failed', null]);
    expect(trunksAt(rows, 3)).toEqual([null]);
  });
});

describe('Words', () => {
  const step = (tool: string, detail: string, f: Partial<{ worded: boolean; running: boolean; failed: boolean }> = {}) =>
    ({ tool, detail, worded: false, running: false, failed: false, ...f });
  it('say what each step is doing, in every agent\'s names', () => {
    expect(did(step('Read', 'src/checkout/total.ts'))).toBe('total.ts');
    expect(doing(step('read_file', 'emails/receipt.tsx', { running: true }))).toBe('Reading receipt.tsx');
    expect(doing(step('Bash', 'Run the tests', { worded: true, running: true }))).toBe('Run the tests');
    expect(doing(step('web_fetch', 'docs.example.com', { running: true }))).toBe('Fetching docs.example.com');
    expect(did(step('mcp__x__y', 'z'))).toContain(' · z');
    expect(did(step('Grep', ''))).toBe('Grep');
    const a = { ...newSubagent('a', 'Fix'), steps: [step('Edit', 'a/b.ts', { running: true })] };
    expect(nowDoing(a)).toBe('Editing b.ts');
    expect(nowDoing(newSubagent('b', 'x'))).toBe('Starting…');
    expect(outcome({ ...newSubagent('c', 'x'), state: 'failed', error: 'API error: overloaded', text: 'partial' })).toBe('API error: overloaded');
    expect(outcome({ ...newSubagent('c', 'x'), state: 'done', text: 'Fixed in `total.ts`.' })).toBe('Fixed in total.ts.');
    expect(outcome({ ...newSubagent('c', 'x'), state: 'cancelled' })).toBe('Stopped');
    expect(outcome({ ...newSubagent('c', 'x'), state: 'done' })).toBe('Done');
  });
  it('times and totals as the Mac writes them', () => {
    expect([duration(-3), duration(41), duration(97), duration(3600 + 300), duration(1e12)]).toEqual(['0s', '41s', '1m 37s', '1h 05m', '2400h 00m']);
    expect([compact(900), compact(1152), compact(143_400)]).toEqual(['900', '1.2K', '143K']);
  });
  it('folded, the header still says what is going on', () => {
    const busy = { ...newSubagent('b', 'Fix the double discount'), steps: [step('Bash', 'Run the checkout tests', { worded: true, running: true })] };
    const done = { ...newSubagent('a', 'Map'), state: 'done' as const };
    expect(subtitle([done, busy], false)).toBe('Fix the double discount · Run the checkout tests');
    expect(subtitle([done, busy], true)).toBe('1 of 2 done');
    expect(subtitle([busy], true)).toBe('Fix the double discount');
    expect(subtitle([done], false)).toBe('Map');
  });
  it('the tools ActivitySummary gained', () => {
    expect(category('web_extract')).toBe('web');
    for (const t of ['spawn_subagent', 'subagent_spawn', 'delegate_task', 'AgentSwarm', 'workflow']) expect(category(t)).toBe('agent');
  });
});

describe('Finished ones leave once the user has moved on', () => {
  it('as the Mac', () => {
    const t = 1_000_000_000;
    const done = { ...newSubagent('d', 'd'), state: 'done' as const, start: t, end: t + 10_000 };
    const busy = { ...newSubagent('b', 'b'), start: t };
    expect(currentSubagents([done, busy], t + 5_000).map(a => a.id)).toEqual(['d', 'b']);
    expect(currentSubagents([done, busy], t + 50_000).map(a => a.id)).toEqual(['b']);
    expect(currentSubagents([done], undefined)).toEqual([]);
    // One that ended as the user spoke is still news.
    expect(currentSubagents([done], t + 10_000).map(a => a.id)).toEqual(['d']);
  });
});

describe('The machine is asked when there can be news, and never twice at once', () => {
  it('follows the Mac\'s cadence', async () => {
    const m = new SubagentsModel();
    let clock = 1_000_000;
    m.clock = () => clock;
    const asked: string[] = [];
    let state = 'running';
    const exec = async (cmd: string) => {
      asked.push(cmd);
      return `{"v":1,"now":1000,"agents":[{"id":"a","title":"T","state":"${state}","sum":"1"}]}`;
    };
    const spawn: TranscriptItem[] = [{ id: 's0', kind: { t: 'toolUse', name: 'Agent', summary: '', detail: '' } }];
    const poll = (items: TranscriptItem[], extra: Partial<Parameters<SubagentsModel['poll']>[0]> = {}) =>
      m.poll({ agent: 'claude', path: '/t.jsonl', started: 0, items, working: false, exec, ...extra });
    await poll([]);
    expect(asked).toHaveLength(1);
    expect(m.agents).toHaveLength(1);
    expect(m.get().clockOffset).toBe(1000 - clock);
    await poll([]);
    expect(asked).toHaveLength(1);
    clock += 1_000;
    await poll([]);                        // 1.5 s while one works
    expect(asked).toHaveLength(1);
    clock += 600;
    await poll([]);
    expect(asked).toHaveLength(2);
    await poll(spawn);                     // a new one: at once
    expect(asked).toHaveLength(3);
    state = 'done';
    await poll([], { path: '/other.jsonl' });
    expect(asked).toHaveLength(4);
    expect(m.agents[0].state).toBe('done');
    // None at work and the agent idle: every 30 s.
    clock += 29_000;
    await poll([], { path: '/other.jsonl' });
    expect(asked).toHaveLength(4);
    clock += 1_100;
    await poll([], { path: '/other.jsonl', working: true });
    expect(asked).toHaveLength(5);
    clock += 5_000;                        // while the agent works: every 6 s
    await poll([], { path: '/other.jsonl', working: true });
    expect(asked).toHaveLength(5);
    clock += 1_100;
    await poll([], { path: '/other.jsonl' });
    expect(asked).toHaveLength(6);
    // Nothing ever started: not asked again until something is.
    const quiet = new SubagentsModel();
    quiet.clock = () => clock;
    let q = 0;
    const none = async () => { q++; return '{"now":1,"agents":[]}'; };
    await quiet.poll({ agent: 'codex', path: '/q', started: 0, items: [], working: true, exec: none });
    clock += 3_600_000;
    await quiet.poll({ agent: 'codex', path: '/q', started: 0, items: [], working: true, exec: none });
    expect(q).toBe(1);
    await quiet.poll({ agent: 'codex', path: '/q', started: 0, items: [{ id: 'x', kind: { t: 'toolUse', name: 'spawn_agent', summary: '', detail: '' } }], working: true, exec: none });
    expect(q).toBe(2);
    // ...and for 20 s after a spawn, its record is looked for every 1.5 s.
    clock += 1_600;
    await quiet.poll({ agent: 'codex', path: '/q', started: 0, items: [{ id: 'x', kind: { t: 'toolUse', name: 'spawn_agent', summary: '', detail: '' } }], working: true, exec: none });
    expect(q).toBe(3);
    await m.poll({ agent: 'gemini', path: '/t', started: 0, items: [], working: false, exec });
    expect(asked).toHaveLength(6);
  });

  it('a slow link is asked less often, and never twice at once', async () => {
    const m = new SubagentsModel();
    let clock = 0;
    m.clock = () => clock;
    let calls = 0;
    let release: () => void = () => {};
    const exec = (_: string) => { calls++; return new Promise<string>(r => { release = () => { clock += 2_000; r('{"now":1,"agents":[{"id":"a","state":"running"}]}'); }; }); };
    const p = m.poll({ agent: 'claude', path: '/t', started: 0, items: [], working: false, exec });
    await m.poll({ agent: 'claude', path: '/t', started: 0, items: [], working: false, exec });
    expect(calls).toBe(1);
    release();
    await p;
    clock += 7_900;                        // 4 × 2 s round trip
    await m.poll({ agent: 'claude', path: '/t', started: 0, items: [], working: false, exec: async () => { calls++; return ''; } });
    expect(calls).toBe(1);
    clock += 200;
    await m.poll({ agent: 'claude', path: '/t', started: 0, items: [], working: false, exec: async () => { calls++; return ''; } });
    expect(calls).toBe(2);
  });

  it('sends the script only when the machine asks for it, and nothing without an answer', async () => {
    const m = new SubagentsModel();
    const cmds: string[] = [];
    await m.poll({ agent: 'claude', path: '/t', started: 7, items: [], working: false,
      exec: async c => { cmds.push(c); return cmds.length === 1 ? 'send\n' : '{"now":1,"agents":[]}'; } });
    expect(cmds).toHaveLength(2);
    expect(cmds[0]).not.toContain('BROMURE_PY');
    expect(cmds[1]).toContain("<<'BROMURE_PY'");
    expect(cmds[1]).toContain(SUBAGENT_READER_NAME);
    const n = new SubagentsModel();
    let asked = 0;
    await n.poll({ agent: 'claude', path: '/t', started: 0, items: [], working: false, exec: async () => { asked++; throw new Error('gone'); } });
    expect(asked).toBe(1);
    expect(n.agents).toEqual([]);
  });
});
