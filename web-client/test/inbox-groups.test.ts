import { describe, it, expect } from 'vitest';
import { DecisionInboxModel, memoryStore, type DecisionConsent, type DecisionInboxHost, type SessionBucket } from '../src/features/inbox/model';
import { closingQuestion, type DecisionGroup } from '../src/features/inbox/groups';
import type { AgentSession } from '../src/core/remote/types';
import type { CodingTask } from '../src/features/boards/model';
import type { TranscriptItem } from '../src/features/stage/transcript/types';

// A port of the "Groups" cases of Tests/AgentCodingTests/DecisionInboxTests.swift.

let seq = 0;
const uuid = () => `00000000-0000-4000-9000-${String(++seq).padStart(12, '0')}`;
const iso = (ms: number) => new Date(ms).toISOString();

class FakeHost implements DecisionInboxHost {
  ss: AgentSession[] = [];
  buckets = new Map<string, SessionBucket>();
  transcripts = new Map<string, TranscriptItem[]>();
  screens = new Map<string, string>();
  ts: CodingTask[] = [];
  cs: DecisionConsent[] = [];
  sent: [string, string][] = [];
  pressed: [string, string[]][] = [];
  answered: [string, string[]][] = [];
  sessions() { return this.ss; }
  bucket(s: AgentSession) { return this.buckets.get(s.id) ?? 'idle'; }
  workspaceName() { return 'ws'; }
  tasks() { return this.ts; }
  consents() { return this.cs; }
  lastReply() { return undefined; }
  async transcript(s: AgentSession) { return this.transcripts.get(s.id) ?? []; }
  async screen(s: AgentSession) { return this.screens.get(s.id) ?? null; }
  async send(s: AgentSession, text: string) { this.sent.push([s.id, text]); }
  async pressKeys(s: AgentSession, keys: string[]) { this.pressed.push([s.id, keys]); }
  async answerQuestions(s: AgentSession, keys: string[]) { this.answered.push([s.id, keys]); }
  markRead() {}
  async answerTask() { return true; }
  answerConsent() { return true; }
  openChat() {}
  openTask() {}
  add(title: string, bucket: SessionBucket, o: { unread?: boolean; ago?: number } = {}, change: (s: AgentSession) => void = () => {}): AgentSession {
    const s: AgentSession = { id: uuid(), profileID: uuid(), tool: 'claude', title, activeAt: iso(Date.now() - (o.ago ?? 60) * 1000), replies: o.unread ? 2 : 1, readReplies: 1 };
    change(s);
    this.ss.push(s);
    this.buckets.set(s.id, bucket);
    return s;
  }
}

const pad = (s: string, n: number) => (s + ' '.repeat(n)).slice(0, n);
const box = (command: string, title = 'Bash command') => [
  '╭──────────────────────────────────────────────────────────────────────╮',
  `│ ${pad(title, 69)}│`,
  '│                                                                      │',
  `│   ${pad(command, 67)}│`,
  '│                                                                      │',
  '│ Do you want to proceed?                                              │',
  '│ ❯ 1. Yes                                                             │',
  '│   2. No, and tell Claude what to do differently (esc)                │',
  '╰──────────────────────────────────────────────────────────────────────╯',
].join('\n');
const says = (text: string): TranscriptItem[] => [
  { id: 'u', kind: { t: 'userText', text: 'go' }, timestamp: Date.now() },
  { id: 'a', kind: { t: 'assistantText', text }, timestamp: Date.now() },
];
const model = (h: FakeHost) => new DecisionInboxModel(h, memoryStore());
const read = async (m: DecisionInboxModel) => { m.refresh(); for (const d of [...m.needsYou]) await m.load(d.id, true); };
const groups = (m: DecisionInboxModel): DecisionGroup[] => m.rows.flatMap(r => r.t === 'group' ? [r.g] : []);
const sleep = (ms: number) => new Promise(r => setTimeout(r, ms));
const settle = async (m: DecisionInboxModel) => { for (let i = 0; i < 200 && m.batch?.left !== 0; i++) await sleep(10); };
const oneLine = DecisionInboxModel.oneLine;

describe('Decisions inbox: groups', () => {
  it('what takes the same answer is one row; consents, tasks and lone messages stay their own', async () => {
    const h = new FakeHost();
    for (let i = 0; i < 3; i++) {
      const s = h.add(`approve ${i}`, 'needsYou', { ago: 10 + i }, s => { s.awaitingAnswer = true; });
      h.screens.set(s.id, box(`npm test ${i}`));
    }
    for (let i = 0; i < 2; i++) h.add(`quota ${i}`, 'needsYou', { ago: 30 }, s => { s.providerError = 'quota'; });
    h.add('blocked', 'needsYou', { ago: 40 }, s => { s.providerError = 'blocked'; });
    for (let i = 0; i < 2; i++) h.transcripts.set(h.add(`asks ${i}`, 'idle', { unread: true, ago: 50 }).id, says('Pushed v5.8 to `x`. Want me to open the PR?'));
    for (let i = 0; i < 2; i++) h.transcripts.set(h.add(`done ${i}`, 'idle', { unread: true, ago: 60 }).id, says('All done.'));
    h.cs = [0, 1].map(() => ({ id: uuid(), title: 'Install x?', message: 'm', choices: ['Allow', 'Deny'], denyIndex: 1, askedAt: Date.now() }));
    // A board task's question stays its own too.
    const t = h.add('task', 'needsYou');
    h.ts = [0, 1].map(i => ({ id: uuid(), title: `t${i}`, profileID: uuid(), stage: 'inProgress', createdAt: iso(Date.now()), branchSlug: 'x',
      pendingQuestion: 'Same?', pendingAskID: 'a', ...(i === 0 ? { sessionID: t.id } : {}) } as CodingTask));
    const m = model(h);
    await read(m);
    expect(groups(m).map(g => g.kind)).toEqual(['approval', 'limit', 'goAhead']);
    expect(groups(m).map(g => g.members.length)).toEqual([3, 2, 2]);
    // Two consents, two tasks, the blocked one, two finished turns (three fold).
    expect(m.rows.length).toBe(3 + 7);
    expect(groups(m)[0].actions).toEqual([{ t: 'pick', label: 'Yes' }]);
    m.setGrouping(false);
    expect(groups(m)).toEqual([]);
    expect(m.rows.length).toBe(m.needsYou.length);
  });

  it('three finished turns fold; the same single-select question folds and offers its options', async () => {
    const h = new FakeHost();
    for (let i = 0; i < 3; i++) h.transcripts.set(h.add(`done ${i}`, 'idle', { unread: true }).id, says('All done.'));
    for (let i = 0; i < 2; i++) {
      const s = h.add(`q ${i}`, 'needsYou');
      h.transcripts.set(s.id, [...says('one thing'), { id: 'q', kind: { t: 'question', q: {
        question: 'Which port?', header: '', multiSelect: false, options: [{ label: '8080', description: '' }, { label: '3000', description: '' }] } } }]);
    }
    const m = model(h);
    await read(m);
    const byKind = Object.fromEntries(groups(m).map(g => [g.kind, g]));
    expect(byKind.finished.members.length).toBe(3);
    expect(byKind.finished.actions).toEqual([{ t: 'done' }]);
    expect(byKind.question.actions).toEqual([{ t: 'answer', index: 0, label: '8080' }, { t: 'answer', index: 1, label: '3000' }]);
  });

  it("an approval's group offers the option Return picks, never a \"don't ask again\" one", async () => {
    const h = new FakeHost();
    for (let i = 0; i < 2; i++) {
      const s = h.add(`a${i}`, 'needsYou', {}, s => { s.awaitingAnswer = true; });
      h.screens.set(s.id, box(`make ${i}`).replace('❯ 1. Yes      ', "  1. Yes      ").replace(
        '│   2. No, and', "│ ❯ 2. Yes, and don't ask again for make                              │\n│   3. No, and").replace('2. No, and', '3. No, and'));
    }
    const m = model(h);
    await read(m);
    // The dialog's own highlight sits on the blanket approval.
    const p = m.details[m.needsYou[0].id].prompt!;
    expect(p.options.find(o => o.index === p.selectedOption)?.label).toMatch(/don't ask again/);
    expect(groups(m)[0]?.actions).toEqual([{ t: 'pick', label: 'Yes' }]);
  });

  it('a closing question: its last sentence, in any script; none when it ends otherwise', () => {
    expect(closingQuestion('Pushed v5.8 to app.ts. Want me to open it?', oneLine)).toBe('Want me to open it?');
    expect(closingQuestion('Done.\n\n**Shall I merge?**\n', oneLine)).toBe('Shall I merge?');
    expect(closingQuestion('完成了。要我合并吗？', oneLine)).toBe('要我合并吗？');
    expect(closingQuestion('Why did it fail? A race.', oneLine)).toBeUndefined();
    expect(closingQuestion('', oneLine)).toBeUndefined();
    // A dot inside a word ends no sentence, even after the last one that does.
    expect(closingQuestion('Tests pass. Shall I bump it to v5.8 in app.ts?', oneLine)).toBe('Shall I bump it to v5.8 in app.ts?');
  });

  it("an answer to a group is held for Undo: nothing pressed, and taken back it's all there again", async () => {
    const h = new FakeHost();
    for (let i = 0; i < 3; i++) h.screens.set(h.add(`a${i}`, 'needsYou', {}, s => { s.awaitingAnswer = true; }).id, box(`make ${i}`));
    const m = model(h);
    m.undoWindow = 60_000;
    await read(m);
    const g = groups(m)[0];
    m.answerGroup(g, g.actions[0]);
    expect(m.needsYou).toEqual([]);
    m.refresh();
    expect(m.needsYou).toEqual([]);
    expect(h.pressed).toEqual([]);
    m.undoBatch();
    expect(m.needsYou.length).toBe(3);
    expect(m.batch).toBeUndefined();
    expect(h.pressed).toEqual([]);
  });

  it('an approval of a group goes to each still asking the same; one that changed comes back unanswered, one left out stays', async () => {
    const h = new FakeHost();
    const s = [0, 1, 2, 3].map(i => {
      const x = h.add(`a${i}`, 'needsYou', { ago: i }, s => { s.awaitingAnswer = true; });
      h.screens.set(x.id, box(`make ${i}`));
      return x;
    });
    const m = model(h);
    m.undoWindow = 50;
    await read(m);
    const g = groups(m)[0];
    m.toggleSkipped('s:' + s[3].id);
    m.answerGroup(g, g.actions[0]);
    // Another command on its screen before the answer goes out.
    h.screens.set(s[1].id, box('rm -rf /'));
    await settle(m);
    expect(new Set(h.pressed.map(p => p[0]))).toEqual(new Set([s[0].id, s[2].id]));
    expect(h.pressed.every(p => p[1].join(' ') === 'Enter')).toBe(true);
    expect(m.batch?.failed).toBe(1);
    expect(new Set(m.needsYou.map(d => d.sessionID))).toEqual(new Set([s[1].id, s[3].id]));
    expect(m.errors['s:' + s[1].id]).toBeDefined();
  });

  it('a member whose signature changed since it was shown is not answered, and says why', async () => {
    const h = new FakeHost();
    const s = [0, 1].map(i => {
      const x = h.add(`a${i}`, 'needsYou', {}, s => { s.awaitingAnswer = true; });
      h.screens.set(x.id, box(`make ${i}`));
      return x;
    });
    const m = model(h);
    m.undoWindow = 50;
    await read(m);
    const g = groups(m)[0];
    m.answerGroup(g, g.actions[0]);
    // It replied meanwhile: another message than the one on show.
    s[0].replies = 5;
    m.refresh();
    await settle(m);
    expect(h.pressed.map(p => p[0])).toEqual([s[1].id]);
    expect(m.errors['s:' + s[0].id]).toMatch(/asked something else/);
    expect(m.needsYou.map(d => d.sessionID)).toEqual([s[0].id]);
  });

  it('a reply to a group reaches every agent; a second answer sends the held one first', async () => {
    const h = new FakeHost();
    for (let i = 0; i < 2; i++) h.transcripts.set(h.add(`asks ${i}`, 'idle', { unread: true }).id, says('Shall I?'));
    for (let i = 0; i < 3; i++) h.transcripts.set(h.add(`done ${i}`, 'idle', { unread: true }).id, says('Done.'));
    const m = model(h);
    m.undoWindow = 60_000;
    await read(m);
    const ask = groups(m).find(g => g.kind === 'goAhead')!, fin = groups(m).find(g => g.kind === 'finished')!;
    m.answerGroup(ask, { t: 'reply', text: 'Yes, squash first.' });
    expect(h.sent).toEqual([]);
    m.undoWindow = 50;
    m.answerGroup(fin, { t: 'done' });
    await settle(m);
    for (let i = 0; i < 100 && h.sent.length < 2; i++) await sleep(10);
    expect(h.sent.map(x => x[1])).toEqual(['Yes, squash first.', 'Yes, squash first.']);
    expect(m.needsYou).toEqual([]);
    expect(m.done.length).toBe(5);
  });

  it('the keyboard steps over a folded group as one row, and into an open one', async () => {
    const h = new FakeHost();
    for (let i = 0; i < 2; i++) h.screens.set(h.add(`a${i}`, 'needsYou', { ago: i }, s => { s.awaitingAnswer = true; }).id, box(`make ${i}`));
    h.add('blocked', 'needsYou', { ago: 90 }, s => { s.providerError = 'blocked'; });
    const m = model(h);
    await read(m);
    const g = groups(m)[0];
    expect(m.focusID).toBe(g.id);
    m.step(1);
    expect(m.focusID).toBe(m.needsYou[2].id);
    m.toggleGroup(g.id);
    m.step(1);
    expect(m.focusID).toBe(g.members[0].id);
    // The reader goes through its messages too.
    m.open(g.members[1].id);
    m.step(1);
    expect(m.openID).toBe(m.needsYou[2].id);
  });
});

describe('a conversation that could not be read at first', () => {
  it('is read again, and folds; a read that fails later takes nothing back', async () => {
    const h = new FakeHost();
    const all = [0, 1, 2].map(i => h.add(`a${i}`, 'idle', { unread: true, ago: i }));
    const asks = h.add('asks', 'needsYou', { ago: 9 }, s => { s.awaitingAnswer = true; });
    h.screens.set(asks.id, box('make'));
    let now = Date.now();
    const m = new DecisionInboxModel(h, memoryStore(), () => now);
    const groups = () => m.rows.flatMap(r => r.t === 'group' ? [r.g] : []);
    m.refresh();
    for (const id of m.needsYou.map(d => d.id)) await m.load(id, true);
    // Not read isn't "says nothing"; a dialog needs no conversation.
    for (const s of all) expect(m.details['s:' + s.id]).toBeUndefined();
    expect(m.details['s:' + asks.id]?.prompt).toBeTruthy();
    expect(m.loading.size).toBe(0);
    for (const s of all) h.transcripts.set(s.id, [
      { id: '0', kind: { t: 'userText', text: 'go' } }, { id: '1', kind: { t: 'assistantText', text: 'Shall I go ahead?' } },
    ] as TranscriptItem[]);
    for (let i = 0; i < 20 && groups()[0]?.members.length !== 3; i++) {
      now += 5_000;
      m.refresh();
      await new Promise(r => setTimeout(r, 5));
    }
    expect(groups().map(g => [g.kind, g.members.length])).toEqual([['goAhead', 3]]);
    h.transcripts.clear();
    await m.load('s:' + all[0].id, true);
    expect(groups()[0].members.length).toBe(3);
  });
});
