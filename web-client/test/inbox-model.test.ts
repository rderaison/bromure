import { describe, it, expect, vi } from 'vitest';
import {
  DecisionInboxModel, answerKeys, memoryStore, sender, takesWords, type DecisionConsent, type DecisionInboxHost, type SessionBucket,
} from '../src/features/inbox/model';
import { answerKeysCommand, confirmKey, confirmPayload, paneTargetChat, SELECTED_OPTION_IN_TARGET, PICKER_VISIBLE_IN_TARGET, textKey, textPayload, overLimit, TEXT_LIMIT } from '../src/features/stage/transcript/guestCommands';
import { classify, keysPicking } from '../src/features/inbox/screen';
import { RemoteInboxHost, consentsOf, followSessionSend, tabIndex } from '../src/features/inbox/host';
import type { AgentSession } from '../src/core/remote/types';
import type { CodingTask } from '../src/features/boards/model';
import type { TranscriptItem, TranscriptQuestion } from '../src/features/stage/transcript/types';

// A port of Tests/AgentCodingTests/DecisionInboxTests.swift: the same cases,
// the same expectations.

let seq = 0;
const uuid = () => `00000000-0000-4000-8000-${String(++seq).padStart(12, '0')}`;
const iso = (ms: number) => new Date(ms).toISOString();
const user = (text: string, id = ++seq): TranscriptItem => ({ id: String(id), kind: { t: 'userText', text } });
const agent = (text: string, id = ++seq): TranscriptItem => ({ id: String(id), kind: { t: 'assistantText', text } });
const q = (question: string, labels: string[], o: Partial<TranscriptQuestion> = {}, timestamp?: number): TranscriptItem => ({
  id: String(++seq), timestamp,
  kind: { t: 'question', q: { question, header: o.header ?? '', multiSelect: o.multiSelect ?? false, options: labels.map(label => ({ label, description: '' })) } },
});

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
  read: string[] = [];
  taskAnswers: [string, string][] = [];
  consentAnswers: [string, number][] = [];
  sendFails = false;

  sessions() { return this.ss; }
  bucket(s: AgentSession) { return this.buckets.get(s.id) ?? 'idle'; }
  workspaceName() { return 'ws'; }
  tasks() { return this.ts; }
  consents() { return this.cs; }
  lastReply() { return undefined; }
  async transcript(s: AgentSession) { return this.transcripts.get(s.id) ?? []; }
  async screen(s: AgentSession) { return this.screens.get(s.id) ?? null; }
  async send(s: AgentSession, text: string) { if (this.sendFails) throw new Error('nope'); this.sent.push([s.id, text]); }
  async pressKeys(s: AgentSession, keys: string[]) { this.pressed.push([s.id, keys]); }
  async answerQuestions(s: AgentSession, keys: string[]) { this.answered.push([s.id, keys]); }
  markRead(id: string) { this.read.push(id); }
  async answerTask(taskID: string, _ask: string | undefined, text: string) { this.taskAnswers.push([taskID, text]); return true; }
  answerConsent(id: string, choice: number) { this.consentAnswers.push([id, choice]); return true; }
  openChat() {}
  openTask() {}

  add(title: string, bucket: SessionBucket, o: { unread?: boolean; ago?: number } = {}, change: (s: AgentSession) => void = () => {}): AgentSession {
    const s: AgentSession = {
      id: uuid(), profileID: uuid(), tool: 'claude', title, activeAt: iso(Date.now() - (o.ago ?? 60) * 1000),
      replies: o.unread ? 2 : 1, readReplies: 1,
    };
    change(s);
    this.ss.push(s);
    this.buckets.set(s.id, bucket);
    return s;
  }
}

const model = (h: FakeHost) => new DecisionInboxModel(h, memoryStore());
const task = (o: Partial<CodingTask>): CodingTask => ({ id: uuid(), title: '', profileID: uuid(), stage: 'inProgress', createdAt: iso(Date.now()), branchSlug: 'x', ...o } as CodingTask);
const flush = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };

const proceed = (cmd: string) => [
  '╭──────────────────────────────────────────────╮',
  '│ Bash command                                 │',
  '│                                              │',
  `│   ${cmd}`,
  '│                                              │',
  '│ Do you want to proceed?                      │',
  '│ ❯ 1. Yes                                     │',
  '│   2. No, and tell Claude what to do differently (esc)',
  '╰──────────────────────────────────────────────╯',
].join('\n');

describe('Decisions inbox', () => {
  it('each state lands in its list; the most pressing first', () => {
    const h = new FakeHost();
    h.add('working', 'working');
    h.add('finished, unread', 'idle', { unread: true, ago: 10 });
    h.add('finished, read', 'idle', { ago: 30 });
    h.add('signin', 'needsYou', {}, s => { s.needsSignIn = true; });
    h.add('quota', 'needsYou', { ago: 5 }, s => { s.providerError = 'quota'; });
    h.add('ended', 'ended');
    h.add('archived', 'needsYou', {}, s => { s.archivedAt = iso(Date.now()); });
    h.cs = [{ id: uuid(), title: 'Install x?', message: 'm', choices: ['Allow', 'Deny'], denyIndex: 1, askedAt: Date.now() - 500_000 }];
    const m = model(h);
    m.refresh();
    expect(m.needsYou.map(d => d.subject)).toEqual(['Install x?', 'quota', 'signin', 'finished, unread']);
    expect(m.needsYou.map(d => d.kind)).toEqual(['consent', 'failure', 'signIn', 'turnDone']);
    expect(m.inProgress.map(d => d.subject)).toEqual(['working']);
    expect(m.done.map(d => d.subject)).toEqual(['finished, read']);
  });

  it("a task's question is the task's message, not its session's", async () => {
    const h = new FakeHost();
    const s = h.add('task session', 'needsYou');
    h.ts = [task({ title: 'Dark mode', sessionID: s.id, pendingQuestion: 'Follow the OS?', pendingAskID: uuid() })];
    const m = model(h);
    m.refresh();
    expect(m.needsYou.length).toBe(1);
    const d = m.needsYou[0];
    expect([d.kind, d.subject, d.preview]).toEqual(['taskAsk', 'Dark mode', 'Follow the OS?']);
    expect(await m.reply(d.id, 'Yes')).toBe(true);
    expect(h.taskAnswers[0]?.[1]).toBe('Yes');
    expect(h.sent).toEqual([]);
  });

  it('put away stays away until something new comes in', () => {
    const h = new FakeHost();
    const s = h.add('turn', 'idle', { unread: true });
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    m.dismiss(id);
    expect(m.needsYou).toEqual([]);
    expect(h.read).toEqual([s.id]);
    expect(m.done[0]?.id).toBe(id);
    m.refresh();
    expect(m.needsYou).toEqual([]);
    h.ss[0].replies = 3;
    m.refresh();
    expect(m.needsYou.map(d => d.id)).toEqual([id]);
  });

  it("a question round is read from the transcript and answered with the picker's keys", async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('do it'), agent('One thing first.'), q('Which?', ['A', 'B'], { header: 'Pick' }, Date.now())]);
    h.screens.set(s.id, '☐ Pick\n\nWhich?\n\n❯ 1. A\n  2. B\n  3. Type something.\n\nEnter to select · ↑/↓ to navigate · Esc to cancel');
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    expect(m.needsYou[0].kind).toBe('question');
    expect(m.needsYou[0].preview).toBe('Which?');
    expect(m.details[id]?.message).toBe('One thing first.');
    expect(m.details[id]?.earlier.length).toBe(1);
    expect(await m.answer(id, [[1]])).toBe(true);
    expect(h.answered[0]?.[1]).toEqual(['2', confirmKey('B')]);
    expect(m.needsYou).toEqual([]);
  });

  it('an approval is picked only while the same dialog is on screen', async () => {
    const h = new FakeHost();
    const s = h.add('a', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    const dialog = 'Do you want to proceed?\n❯ 1. Yes\n  2. No, and tell Claude what to do differently (esc)';
    h.screens.set(s.id, dialog);
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    expect(m.details[id]?.prompt).toBeTruthy();
    expect(m.needsYou[0].kind).toBe('approval');
    h.screens.set(s.id, '$ ');
    expect(await m.pick(id, 1)).toBe(false);
    expect(h.pressed).toEqual([]);
    expect(m.errors[id]).toBeTruthy();
    h.screens.set(s.id, dialog);
    await m.load(id, true);
    expect(await m.pick(id, 2)).toBe(true);
    expect(h.pressed[0]?.[1]).toEqual(['Down', 'Enter']);
  });

  it('a reply that fails stays in For you, with why', async () => {
    const h = new FakeHost();
    h.add('turn', 'idle', { unread: true });
    h.sendFails = true;
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    expect(await m.reply(id, 'go on')).toBe(false);
    expect(m.errors[id]).toBe('nope');
    expect(m.needsYou.map(d => d.id)).toEqual([id]);
    h.sendFails = false;
    expect(await m.reply(id, 'go on')).toBe(true);
    expect(m.needsYou).toEqual([]);
  });

  it('a consent is answered by its id', () => {
    const h = new FakeHost();
    const cid = uuid();
    h.cs = [{ id: cid, title: 't', message: 'm', choices: ['Allow', 'Deny'], denyIndex: 1, deadline: Date.now() + 60_000, askedAt: Date.now() }];
    const m = model(h);
    m.refresh();
    expect(m.choose('c:' + cid, 1)).toBe(true);
    expect(h.consentAnswers[0]?.[1]).toBe(1);
  });

  it("detail: the round, the agent's words, the turns before — host notices aren't the user's", () => {
    const items: TranscriptItem[] = [
      user('first'), agent('ok'), user('[Delegation notice] something'), user('second'),
      agent('working on it'), agent('Need a call.'), { id: 'x', kind: { t: 'thinking', text: 'hm' } },
    ];
    const d = DecisionInboxModel.detail(items, 'x');
    expect(d.message).toBe('Need a call.');
    expect(d.questions).toEqual([]);
    expect(d.earlier.flatMap(i => i.kind.t === 'userText' ? [i.kind.text] : [])).toEqual(['first', 'second']);
  });

  it('question keys: single-select its digit alone; multi-select toggles then Right (and Enter last)', () => {
    const single = { question: 'a', header: '', multiSelect: false, options: [{ label: 'x', description: '' }, { label: 'y', description: '' }] };
    const multi = { ...single, question: 'b', multiSelect: true };
    expect(answerKeys([single, multi], [[1], [1, 0]])).toEqual(['2', '1', '2', 'Right', 'Enter']);
    expect(answerKeys([multi, single], [[], [0]])).toEqual(['Right', '1', 'Enter']);
    // One single-select: its confirm key after the digit, for a picker
    // from before 2.1 (Enter only while it still shows the pick).
    expect(answerKeys([single], [[0]])).toEqual(['1', confirmKey('x')]);
    expect(answerKeys([single, single], [[1], [0]])).toEqual(['2', '1', 'Enter']);
    // Finding: "Inbox can submit the wrong option after the terminal cursor
    // moves": no arrows counted from the first row; the digit picks its row
    // wherever the cursor is.
    for (const s of [0, 1]) expect(answerKeys([single], [[s]])).toEqual([String(s + 1), confirmKey(['x', 'y'][s])]);
  });

  // Finding: "Digit-only answers leave older Claude pickers waiting for
  // confirmation" (SwitchboardKeys.confirm, PaneTypeGuard.answerKeysCommand).
  it('a lone single-select: confirm key = Swift\'s; Enter only while the picker shows the pick', () => {
    // Data("Beta option".utf8).base64EncodedString()
    expect(confirmKey('Beta option')).toBe('Confirm:QmV0YSBvcHRpb24=');
    expect(confirmKey(' A very long option label, longer than a row \n x')).toBe('Confirm:' + btoa('A very long option label'));
    expect(confirmKey('  \n ')).toBeNull();
    expect(confirmPayload('Confirm:QmV0YSBvcHRpb24=')).toBe('QmV0YSBvcHRpb24=');
    expect(confirmPayload("Confirm:'; rm -rf /")).toBeNull();
    const cmd = answerKeysCommand(paneTargetChat({ window: 2 }), ['2', 'Confirm:QmV0YSBvcHRpb24=']);
    const picker = "tmux capture-pane -p -t \"$_bt\" 2>/dev/null | grep -qiE 'enter to (select|confirm)|space to toggle|enter to submit'";
    // Only the highlighted option counts: the digit's number and the label
    // (Finding: "Whitespace removal can confirm the default on an unrelated picker").
    const label = "{ _hl=\"$(" + SELECTED_OPTION_IN_TARGET + ")\"; case \"$_hl\" in \"❯$_dk.$_cl\"*|\"›$_dk.$_cl\"*|\">$_dk.$_cl\"*) true;; *) false;; esac; }";
    // Only after the digit went in (Finding: "A late picker can submit the
    // default option after the selected digit was skipped"); wrapped labels
    // match (whitespace gone) and a picker up without it fails.
    expect(cmd).toContain("; sleep 1; { _bg || exit 1; [ -n \"$_dg\" ] || exit 1; _cl=\"$(printf %s 'QmV0YSBvcHRpb24=' | base64 -d | tr -d '[:space:]')\"; "
      + "[ -n \"$_cl\" ] || exit 1; if " + picker + "; then " + label + " || exit 1; "
      + "tmux send-keys -t \"$_bt\" Enter || exit 1; sleep 1; if " + picker + " && " + label + "; then exit 1; fi; fi; }");
    expect(answerKeysCommand(paneTargetChat({ window: 2 }), ["Confirm:'; rm -rf /"])).toBe('');
  });

  it("one line: markdown's marks and newlines go", () => {
    expect(DecisionInboxModel.oneLine('I did it.\n\n- **Headline:** new\n# Next')).toBe('I did it. Headline: new Next');
    expect(DecisionInboxModel.oneLine('Faster:\n\n| Path | ms |\n| :-- | --: |\n| `/a` | **9** |\n\n```mermaid\nA-->B\n```\nNext?'))
      .toBe('Faster: Path · ms /a · 9 Next?');
    expect(DecisionInboxModel.oneLine('```\nmake test\n```')).toBe('make test');
  });

  it('another permission box with the same Yes/No is another dialog: nothing pressed', async () => {
    const h = new FakeHost();
    const s = h.add('a', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.screens.set(s.id, proceed('ls -la'));
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    const shown = m.details[id]?.prompt;
    expect(shown).toBeTruthy();
    expect(shown!.detail).not.toBe('');
    h.screens.set(s.id, proceed('rm -rf /srv/data'));
    expect(await m.pick(id, 1)).toBe(false);
    // The refusal re-reads the screen: read the first box again, then decline
    // with the other one up.
    await new Promise(r => setTimeout(r, 0));
    h.screens.set(s.id, proceed('ls -la'));
    await m.load(id, true);
    h.screens.set(s.id, proceed('rm -rf /srv/data'));
    expect(await m.decline(id)).toBe(false);
    expect(h.pressed).toEqual([]);
  });

  it('a trust box without its folder never matches the next one', () => {
    const p = (detail: string) => ({ kind: 'trust' as const, detail, canAnswerTrust: false, trustKeys: [], loginMethods: [], awaitingCode: false, title: '', options: [], partial: false });
    expect(DecisionInboxModel.sameDialog(p(''), p(''))).toBe(false);
    expect(DecisionInboxModel.sameDialog(p('/home/ubuntu/api'), p('/home/ubuntu/api'))).toBe(true);
    expect(DecisionInboxModel.sameDialog(p('/home/ubuntu/evil'), p('/home/ubuntu/api'))).toBe(false);
  });

  it("a question round's keys go only to that round, with its picker on screen", async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('go'), q('Which?', ['A', 'B'])]);
    h.screens.set(s.id, 'Which?\n❯ 1. A\n  2. B\nEnter to select');
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    h.screens.set(s.id, proceed('psql prod') + '\nEnter to select');
    expect(await m.answer(id, [[0]])).toBe(false);
    h.screens.set(s.id, 'Which?\n❯ 1. A\n  2. B\nEnter to select');
    const t = h.transcripts.get(s.id)!;
    t.push(q('Deploy where?', ['A', 'B']));
    t.splice(1, 1);
    expect(await m.answer(id, [[0]])).toBe(false);
    expect(h.answered).toEqual([]);
  });

  it('dismissing a question hides that question, not the next one in the same turn', async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('go'), q('Which?', ['A', 'B'])]);
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    m.dismiss(id);
    expect(m.needsYou).toEqual([]);
    await m.load(id, true);
    expect(m.needsYou).toEqual([]);
    h.transcripts.get(s.id)![1] = q('And this?', ['C']);
    await m.load(id, true);
    expect(m.needsYou.map(d => d.preview)).toEqual(['And this?']);
  });

  // Finding: "Dismissed sessions stop checking for new questions within the
  // same turn": only what's on show was read again.
  it('put away, the next question in the same turn shows by the timer refresh alone', async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('go'), q('Which?', ['A', 'B'])]);
    let skew = 0;
    const m = new DecisionInboxModel(h, memoryStore(), () => Date.now() + skew);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    await flush();
    m.dismiss(id);
    await flush();
    expect(m.needsYou).toEqual([]);
    // Nothing new: rereads keep it away.
    skew = 60_000;
    for (let i = 0; i < 3; i++) { m.refresh(); await flush(); }
    expect(m.needsYou).toEqual([]);
    // The agent asks something else; only the timer's refresh runs.
    h.transcripts.get(s.id)![1] = q('And this?', ['C']);
    skew = 120_000;
    for (let i = 0; i < 5 && m.needsYou.length === 0; i++) { m.refresh(); await flush(); }
    expect(m.needsYou.map(d => d.preview)).toEqual(['And this?']);
  });

  // Finding: "Fixed polling order can indefinitely hide follow-up questions
  // in older dismissed sessions": one read per refresh, always the first
  // eligible one, so with more put away than reads per interval the oldest
  // never had a turn.
  it("twenty put away: the oldest's next question shows by the timer refresh alone", async () => {
    const h = new FakeHost();
    const ss = Array.from({ length: 20 }, (_, i) => {
      const s = h.add(`q${i}`, 'needsYou', { ago: 100 - i }, s => { s.awaitingAnswer = true; });
      h.transcripts.set(s.id, [user('go'), q('Which?', ['A', 'B'])]);
      return s;
    });
    let skew = 0;
    const m = new DecisionInboxModel(h, memoryStore(), () => Date.now() + skew);
    m.refresh();
    for (const d of [...m.needsYou]) await m.load(d.id, true);
    await flush();
    for (const s of ss) {
      const d = m.needsYou.find(x => x.sessionID === s.id);
      if (d) m.dismiss(d.id);
      await flush();
    }
    expect(m.needsYou).toEqual([]);
    h.transcripts.get(ss[0].id)![1] = q('And this?', ['C']);
    // Every one is due at every tick: only the order decides.
    for (let i = 0; i < 60 && m.needsYou.length === 0; i++) {
      skew += DecisionInboxModel.rereadAfter + 1;
      m.refresh(); await flush();
    }
    expect(m.needsYou.map(d => d.preview)).toEqual(['And this?']);
  });

  it("a Yes/No question's keys never go into a permission box", async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('go'), q('Ship it?', ['Yes', 'No'])]);
    const picker = 'Ship it?\n\n❯ 1. Yes\n  2. No\n  3. Type something.\n\nEnter to select · ↑/↓ to navigate · Esc to cancel';
    h.screens.set(s.id, picker);
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    h.screens.set(s.id, proceed('git push --force origin main'));
    expect(await m.answer(id, [[0]])).toBe(false);
    expect(h.answered).toEqual([]);
    h.screens.set(s.id, picker);
    expect(await m.answer(id, [[0]])).toBe(true);
    expect(h.answered[0]?.[1]).toEqual(['1', confirmKey('Yes')]);
  });

  // Finding CWE-362, "Old option selections carry over to replacement
  // questions": picks made on one round answered another of as many questions.
  it('picks made on a round that was since replaced are refused; nothing is typed', async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('go'), q('Which?', ['A', 'B'])]);
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    const round = m.details[id]!.questions;
    h.transcripts.get(s.id)![1] = q('Delete which?', ['Prod', 'Staging']);
    h.screens.set(s.id, 'Delete which?\n\n❯ 1. Prod\n  2. Staging\n  3. Type something.\n\nEnter to select · ↑/↓ to navigate · Esc to cancel');
    await m.load(id, true);
    expect(await m.answer(id, [[1]], round)).toBe(false);
    expect(h.answered).toEqual([]);
    expect(m.errors[id]).toBeDefined();
    expect(await m.answer(id, [[1]], m.details[id]!.questions)).toBe(true);
    expect(h.answered.length).toBe(1);
  });

  it("put away before it was read: the first reading keeps it away, the next question doesn't", async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [user('go'), q('Which?', ['A', 'B'])]);
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    m.dismiss(id);
    expect(m.needsYou).toEqual([]);
    await flush();
    expect(m.details[id]).toBeTruthy();
    m.refresh();
    expect(m.needsYou).toEqual([]);
    h.transcripts.get(s.id)![1] = q('And this?', ['C']);
    await m.load(id, true);
    expect(m.needsYou.map(d => d.preview)).toEqual(['And this?']);
  });

  // Finding: "A failed background screen read brings dismissed approvals
  // back into the inbox": a capture timeout read as "no dialog".
  it('put away, an approval stays away through a failed screen read', async () => {
    const h = new FakeHost();
    const s = h.add('a', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.screens.set(s.id, proceed('ls -la'));
    let skew = 0;
    const m = new DecisionInboxModel(h, memoryStore(), () => Date.now() + skew);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    expect(m.details[id]?.prompt).toBeTruthy();
    m.dismiss(id);
    expect(m.needsYou).toEqual([]);
    // The capture times out; the timer's rereads run.
    h.screens.delete(s.id);
    for (let i = 1; i <= 3; i++) { skew = i * 60_000; m.refresh(); await flush(); }
    expect(m.details[id]?.prompt).toBeTruthy();
    expect(m.details[id]?.screenMissed).toBeFalsy();
    expect(m.needsYou).toEqual([]);
    // Read again: the same dialog, still away.
    h.screens.set(s.id, proceed('ls -la'));
    skew = 240_000; m.refresh(); await flush();
    expect(m.needsYou).toEqual([]);
  });

  it('put away, then a relaunch whose first screen read fails: still away; another dialog shows', async () => {
    const h = new FakeHost();
    const s = h.add('a', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.screens.set(s.id, proceed('ls -la'));
    const store = memoryStore();
    const first = new DecisionInboxModel(h, store);
    first.refresh();
    const id = first.needsYou[0].id;
    await first.load(id, true);
    first.dismiss(id);
    // Relaunched: nothing read yet, and the capture times out.
    h.screens.delete(s.id);
    let skew = 0;
    const m = new DecisionInboxModel(h, store, () => Date.now() + skew);
    m.refresh();
    await m.load(id, true);
    expect(m.details[id]?.screenMissed).toBe(true);
    m.refresh();
    expect(m.needsYou).toEqual([]);
    // The screen reads again, the same dialog: still away.
    h.screens.set(s.id, proceed('ls -la'));
    for (let i = 1; i <= 3; i++) { skew = i * 60_000; m.refresh(); await flush(); }
    expect(m.details[id]?.prompt).toBeTruthy();
    m.refresh();
    expect(m.needsYou).toEqual([]);
    // Another dialog in the same turn: it shows.
    h.screens.set(s.id, proceed('rm -rf /srv/data'));
    for (let i = 4; i <= 6; i++) { skew = i * 60_000; m.refresh(); await flush(); }
    expect(m.needsYou.map(d => d.id)).toEqual([id]);
  });

  it('put away before it was read: a failed screen read keeps the mark until the dialog is read', async () => {
    const h = new FakeHost();
    const s = h.add('a', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    let skew = 0;
    const m = new DecisionInboxModel(h, memoryStore(), () => Date.now() + skew);
    m.refresh();
    const id = m.needsYou[0].id;
    m.dismiss(id);
    await flush();
    expect(m.details[id]?.screenMissed).toBe(true);
    m.refresh();
    expect(m.needsYou).toEqual([]);
    // The screen reads now, the same approval: still away.
    h.screens.set(s.id, proceed('ls -la'));
    skew = 60_000; m.refresh(); await flush();
    expect(m.details[id]?.prompt).toBeTruthy();
    m.refresh();
    expect(m.needsYou).toEqual([]);
  });

  it("put away before it was read: a question asked after that isn't hidden", async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    m.dismiss(id);
    h.transcripts.set(s.id, [user('go'), q('Later?', ['Y'], {}, Date.now() + 5000)]);
    await m.load(id, true);
    expect(m.needsYou.map(d => d.preview)).toEqual(['Later?']);
  });

  it("a Yes/No question doesn't match a permission box's rows, even under the picker's footer", () => {
    const qq = { question: 'Ship?', header: '', multiSelect: false, options: [{ label: 'Yes', description: '' }, { label: 'No', description: '' }] };
    const box = 'Do you want to proceed?\n❯ 1. Yes\n  2. No, and tell Claude what to do differently (esc)\nEnter to select';
    expect(DecisionInboxModel.pickerShows(qq, box)).toBe(false);
    expect(DecisionInboxModel.pickerShows(qq, 'Ship?\n❯ 1. Yes\n  2. No\nEnter to select')).toBe(true);
  });

  it('a put-away mark left unread (a relaunch) is read again, and the next ask shows', async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    const store = memoryStore();
    const id = 's:' + s.id;
    store.set('decisionInbox.dismissed', { [id]: `~1::0@${(Date.now() - 60_000) / 1000}` });
    h.transcripts.set(s.id, [user('go'), q('Asked since?', ['Y'], {}, Date.now())]);
    const m = new DecisionInboxModel(h, store);
    m.refresh();
    expect(m.needsYou).toEqual([]);
    await flush();
    m.refresh();
    expect(m.needsYou.map(d => d.preview)).toEqual(['Asked since?']);
  });

  it("the e2e stub's picker is a question's picker; its permission box a dialog with its command", () => {
    const qq = { question: 'ace2e pick a color t1', header: 'Color', multiSelect: false, options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: 'cool' }] };
    const picker = ['ace2e-stub reply: hello', '', ' ☐ Color', '', ' ace2e pick a color t1', '', ' ❯ 1. Red', '      warm',
      '   2. Blue', '      cool', '   3. Type something.', '', ' Enter to select · ↑/↓ to navigate · Esc to cancel'].join('\n');
    expect(classify(picker, 'claude')).toBeNull();
    expect(DecisionInboxModel.pickerShows(qq, picker, 'claude')).toBe(true);
    const box = ['╭──────────────────────────────────────────────────────────╮',
      '│ Bash command                                             │',
      '│                                                          │',
      '│   echo ace2e-ok-1',
      '│   ace2e permission                                       │',
      '│                                                          │',
      '│ Do you want to proceed?                                  │',
      '│ ❯ 1. Yes                                                 │',
      '│   2. No, and tell Claude what to do differently (esc)    │',
      '╰──────────────────────────────────────────────────────────╯'].join('\n');
    const st = classify(box, 'claude');
    expect(st?.t).toBe('prompt');
    if (st?.t !== 'prompt') return;
    expect(st.p.detail).toContain('ace2e-ok-1');
    expect(st.p.options.map(o => o.index)).toEqual([1, 2]);
    expect(keysPicking(st.p, 2)).toEqual(['Down', 'Enter']);
    expect(DecisionInboxModel.pickerShows(qq, box, 'claude')).toBe(false);
    const st2 = classify(box.replace('ace2e-ok-1', 'ace2e-ok-2'), 'claude');
    if (st2?.t === 'prompt') expect(DecisionInboxModel.sameDialog(st2.p, st.p)).toBe(false);
  });

  it("a rich client reads a server's pending prompt as a consent: its safe choice is the deny", () => {
    const id = uuid(), ws = uuid();
    const asked = Date.now() - 30_000, until = Date.now() + 90_000;
    const [c] = consentsOf({ pendingPrompts: [{ id, profileID: ws, title: 'Install x?', message: 'm', buttons: ['Allow once', "Don't allow"], fallback: 1, askedAt: asked / 1000, deadline: until / 1000 }] } as any, () => false);
    expect([c.id, c.profileID, c.choices]).toEqual([id, ws, ['Allow once', "Don't allow"]]);
    expect(c.denyIndex).toBe(1);
    expect(Math.abs(c.deadline! - until)).toBeLessThan(10);
    expect(Math.abs(c.askedAt - asked)).toBeLessThan(10);
    const [old] = consentsOf({ pendingPrompts: [{ id, profileID: '', title: 't', message: 'm', buttons: ['OK'] }] } as any, () => false);
    expect([old.denyIndex, old.deadline, old.profileID]).toEqual([undefined, undefined, undefined]);
    const [past] = consentsOf({ pendingPrompts: [{ id, buttons: ['OK'], fallback: 3 }] } as any, () => false);
    expect(past.denyIndex).toBeUndefined();
    expect(consentsOf({ pendingPrompts: [{ id, buttons: ['OK'] }] } as any, x => x === id)).toEqual([]);
  });

  it("a finished turn for someone else — a board task's, a delegate's, an answer to another agent — is Done", async () => {
    const h = new FakeHost();
    const mine = h.add('mine', 'idle', { unread: true });
    h.transcripts.set(mine.id, [user('fix it'), agent('Fixed.')]);
    const review = h.add('bromure · Commits', 'idle', { unread: true });
    h.ts = [task({ sessionID: review.id, branchSlug: 'commits' })];
    h.add('delegate', 'idle', { unread: true }, s => { s.delegationID = uuid(); });
    const peer = h.add('Code reviewer', 'asleep', { unread: true });
    h.transcripts.set(peer.id, [user('You review diffs.'), agent('Ready.'),
      user('[Delegation notice] @macdev2 asks you (request 909fac60): review this'), agent('LGTM.')]);
    const m = model(h);
    m.refresh();
    expect(new Set(m.needsYou.map(d => d.subject))).toEqual(new Set(['mine', 'Code reviewer']));
    expect(new Set(m.done.map(d => d.subject))).toEqual(new Set(['bromure · Commits', 'delegate']));
    for (const d of [...m.needsYou]) await m.load(d.id, true);
    expect(m.needsYou.map(d => d.subject)).toEqual(['mine']);
    expect(new Set(m.done.map(d => d.subject))).toEqual(new Set(['bromure · Commits', 'delegate', 'Code reviewer']));
  });

  it('a finished turn waits in the inbox for a day, then Done keeps it a week, its dot on', () => {
    const h = new FakeHost();
    h.add('an hour ago', 'idle', { unread: true, ago: 3600 });
    h.add('two days ago', 'asleep', { unread: true, ago: 2 * 86400 });
    h.add('read, yesterday', 'idle', { ago: 30 * 3600 });
    h.add('ten days ago', 'asleep', { unread: true, ago: 10 * 86400 });
    h.add('quota', 'needsYou', { ago: 3 * 86400 }, s => { s.providerError = 'quota'; });
    const m = model(h);
    m.refresh();
    expect(m.needsYou.map(d => d.subject)).toEqual(['quota', 'an hour ago']);
    expect([m.askCount, m.freshCount]).toEqual([1, 1]);
    expect(m.done.map(d => d.subject)).toEqual(['read, yesterday', 'two days ago']);
    expect(m.done.map(d => d.unread)).toEqual([false, true]);
    m.refresh(Date.now() + 86400_000);
    expect(m.needsYou.map(d => d.subject)).toEqual(['quota']);
    expect(m.done[0]?.subject).toBe('an hour ago');
  });

  it("a notice typed after the user's own finished turn, not answered yet, leaves it theirs; a Done card's session too", async () => {
    const h = new FakeHost();
    const mine = h.add('mine', 'idle', { unread: true });
    h.transcripts.set(mine.id, [user('fix it'), agent('Fixed.'), user('[Delegation notice] @peer says: thanks')]);
    const card = h.add('card done', 'idle', { unread: true });
    h.ts = [task({ stage: 'done', sessionID: card.id })];
    const m = model(h);
    m.refresh();
    for (const d of [...m.needsYou]) await m.load(d.id, true);
    expect(new Set(m.needsYou.map(d => d.subject))).toEqual(new Set(['mine', 'card done']));
  });

  it('a message names its session by its @nickname when it has one', () => {
    const h = new FakeHost();
    h.add('Code reviewer', 'idle', { unread: true }, s => { s.nickname = 'stickler'; });
    h.add('plain', 'idle', { unread: true });
    const m = model(h);
    m.refresh();
    const by = new Map(m.needsYou.map(d => [d.subject, d]));
    const name = (t: string) => (t === 'claude' ? 'Claude Code' : t);
    expect(sender(by.get('Code reviewer')!, name)).toBe('@stickler');
    expect(by.get('plain')!.nickname).toBeUndefined();
    expect(sender(by.get('plain')!, name)).toBe('Claude Code');
  });
});

describe('session send follow-up', () => {
  it('pending, then delivered; an unknown op says the host lost track', async () => {
    let t = 0;
    const replies = [{ status: 202, json: { delivery: 'pending', op: 'o1' } }, { status: 200, json: { delivery: 'pending' } }, { status: 200, json: { delivery: 'typed' } }];
    const r = await followSessionSend('hi', async () => replies.shift()!, async s => { t += s; }, () => t);
    expect(r).toEqual({ t: 'delivered', how: 'typed' });
    const lost = await followSessionSend('hi', async a => a === 'send' ? { status: 202, json: { delivery: 'pending', op: 'o' } } : { status: 200, json: { error: 'unknown send' } }, async s => { t += s; }, () => t);
    expect(lost.t).toBe('unknown');
    const never = await followSessionSend('hi', async () => null);
    expect(never.t).toBe('unknown');
  });
});

describe('remote inbox host: a consent answer that did not arrive', () => {
  // Finding CWE-252, "Failed consent POST permanently hides a pending prompt
  // on the mirror": answered from the inbox, the prompt was kept out until
  // the host dropped it, whether or not the answer got there.
  const prompt = { id: 'p1', title: 'Compromise', message: 'm', buttons: ['Shut down', 'Allow'] };
  const fake = (request: () => Promise<any>) => {
    const host: any = {
      state: { agentSessions: [], workspaces: [], pendingPrompts: [prompt] }, target: { name: 'ark' },
      onState: () => () => {}, request: vi.fn(request), refreshSoon: vi.fn(),
    };
    return { h: new RemoteInboxHost(host, { openChat() {}, openTask() {} }), host };
  };
  it('the finding: a failed POST brings it back to answer again', async () => {
    const { h, host } = fake(async () => { throw Object.assign(new Error('bad gateway'), { status: 502 }); });
    expect(h.answerConsent('p1', 0)).toBe(true);
    expect(h.consents().map(c => c.id)).toEqual([]);
    await flush();
    expect(host.request).toHaveBeenCalledTimes(1);
    expect(h.consents().map(c => c.id)).toEqual(['p1']);
  });
  it('taken, or gone from the server (404): it stays out', async () => {
    for (const request of [async () => ({ ok: true }), async () => { throw Object.assign(new Error('gone'), { status: 404 }); }]) {
      const { h } = fake(request);
      expect(h.answerConsent('p1', 1)).toBe(true);
      await flush();
      expect(h.consents()).toEqual([]);
    }
  });
  it('answered from the inbox right as the cards move: sent, not held off', async () => {
    const { h, host } = fake(async () => ({ ok: true }));
    expect(h.answerConsent('p1', 1)).toBe(true);
    await flush();
    expect(host.request).toHaveBeenCalledWith('POST', '/prompts/p1/answer', { choice: 1 });
  });
});

describe('remote inbox host: what reaches the guest shell', () => {
  const fake = (windowIndex: unknown) => {
    const cmds: string[] = [];
    const host: any = { state: { agentSessions: [], workspaces: [] }, guestExec: async (_: string, c: string) => { cmds.push(c); return 'BROMURE_PICKER'; } };
    const s = { id: 's', profileID: 'p', tool: 'claude', title: 't', windowIndex } as any;
    return { h: new RemoteInboxHost(host, { openChat() {}, openTask() {} }), s, cmds };
  };
  it('a tab index that is not a plain integer never reaches a command', async () => {
    for (const bad of ['1; rm -rf ~', '0', 1.5, -1, null]) {
      expect(tabIndex({ windowIndex: bad } as any)).toBeNull();
      const { h, s, cmds } = fake(bad);
      expect(await h.screen(s)).toBeNull();
      await expect(h.pressKeys(s, ['Enter'])).rejects.toThrow();
      await expect(h.answerQuestions(s, ['1', 'Enter'])).rejects.toThrow();
      expect(cmds).toEqual([]);
    }
    expect(tabIndex({ windowIndex: 3 } as any)).toBe(3);
  });
  it('only allowed keys are pressed, behind the guard', async () => {
    const { h, s, cmds } = fake(2);
    await expect(h.pressKeys(s, ['Enter', 'x; reboot'])).rejects.toThrow();
    await expect(h.pressKeys(s, Array(13).fill('Down'))).rejects.toThrow();
    expect(cmds).toEqual([]);
    await h.pressKeys(s, ['Down', 'Enter']);
    expect(cmds[0]).toMatch(/if _bg; then tmux send-keys -t "\$_bt" Down && sleep 0\.15 && tmux send-keys -t "\$_bt" Enter; fi$/);
  });
});

// An answer in words: Claude Code's picker has a row for one after its
// options ("Type something else"). DecisionInboxTests wordKeys, textKey,
// longWordsRefused.
describe('a question answered in words', () => {
  const opt = (label: string) => ({ label, description: '' });
  const single: TranscriptQuestion = { question: 'a', header: '', multiSelect: false, options: [opt('x'), opt('y')] };
  const multi: TranscriptQuestion = { question: 'b', header: '', multiSelect: true, options: [opt('x'), opt('y')] };

  it('goes into the row after the options', () => {
    const green = textKey('Green please')!;
    // Its row focused by its number, wherever the cursor was.
    expect(answerKeys([single], [[0]], ['Green please'])).toEqual(['3', green, 'Enter']);
    // Multi: picks, the free row (toggled and focused), its text, Enter to
    // confirm, Enter on Next -- then the Submit tab.
    expect(answerKeys([multi], [[0]], [' Mango '])).toEqual(['1', '3', textKey('Mango')!, 'Enter', 'Enter', 'Enter']);
    // Blank words are no answer.
    expect(answerKeys([single], [[1]], ['  \n '])).toEqual(['2', confirmKey('y')]);
    expect(takesWords('claude')).toBe(true);
    expect(takesWords('codex')).toBe(false);
  });

  it('a text key: one line, no control characters, base64 -- nothing else passes', () => {
    const k = textKey('line one\nline two\u001b[31m')!;
    const b64 = textPayload(k)!;
    expect(new TextDecoder().decode(Uint8Array.from(atob(b64), c => c.charCodeAt(0)))).toBe('line one line two[31m');
    expect(textPayload('Text:not base64!')).toBeNull();
    expect(textPayload('Text:' + btoa('a\u0007b'))).toBeNull();
    expect(textPayload("Text:'; rm -rf /")).toBeNull();
    expect(textKey('   ')).toBeNull();
    // At the limit it's typed whole; past it, not at all (never cut).
    expect(atob(textPayload(textKey('x'.repeat(TEXT_LIMIT))!)!).length).toBe(TEXT_LIMIT);
    expect(textKey('x'.repeat(5000))).toBeNull();
    // Characters as the Mac counts them: an emoji with a skin tone is one.
    expect(textKey('👍🏽'.repeat(TEXT_LIMIT))).not.toBeNull();
  });

  it('is typed only while the picker (or its free-text row) is there; otherwise the whole answer fails', () => {
    const k = textKey('Mango')!;
    const cmd = answerKeysCommand(paneTargetChat({ window: 2 }), ['3', k, 'Enter']);
    expect(PICKER_VISIBLE_IN_TARGET).toContain('enter to submit');
    expect(cmd).toContain("{ _bg || exit 1; " + PICKER_VISIBLE_IN_TARGET + " || exit 1; tmux send-keys -t \"$_bt\" -l -- \"$(printf %s '" + textPayload(k) + "' | base64 -d)\" || exit 1; }");
    // A key that isn't a valid text key is not typed.
    expect(answerKeysCommand(paneTargetChat({ window: 2 }), ["Text:'; rm -rf /"])).toBe('');
  });

  it('the finding: past the limit it sends nothing, says why, and keeps the round', async () => {
    const long = 'word '.repeat(500) + 'and the last instruction';   // 2,524 characters
    expect(overLimit(long)).toContain('2,524');
    expect(overLimit('x'.repeat(TEXT_LIMIT))).toBeNull();
    expect(answerKeys([single], [[]], [long])).toEqual([]);

    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; });
    h.transcripts.set(s.id, [q('Which?', ['A', 'B'], { header: 'Pick' }, Date.now())]);
    h.screens.set(s.id, '☐ Pick\n\nWhich?\n\n❯ 1. A\n  2. B\n  3. Type something.\n\nEnter to select · ↑/↓ to navigate · Esc to cancel');
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    expect(m.takesWords(id)).toBe(true);
    expect(await m.answer(id, [[]], undefined, [long])).toBe(false);
    expect(h.answered).toEqual([]);
    expect(m.errors[id]).toContain('2,000');
    expect(m.needsYou.map(d => d.id)).toEqual([id]);
    // Shortened, it goes.
    expect(await m.answer(id, [[]], undefined, ['and the last instruction'])).toBe(true);
    expect(h.answered[0]?.[1]).toEqual(['3', textKey('and the last instruction'), 'Enter']);
    expect(m.errors[id]).toBeUndefined();
  });

  it("another agent's picker is answered by its options: words aren't sent", async () => {
    const h = new FakeHost();
    const s = h.add('q', 'needsYou', {}, s => { s.awaitingAnswer = true; s.tool = 'codex'; });
    h.transcripts.set(s.id, [q('Which?', ['A', 'B'], { header: 'Pick' }, Date.now())]);
    h.screens.set(s.id, '☐ Pick\n\nWhich?\n\n❯ 1. A\n  2. B\n\nEnter to select · ↑/↓ to navigate · Esc to cancel');
    const m = model(h);
    m.refresh();
    const id = m.needsYou[0].id;
    await m.load(id, true);
    expect(m.takesWords(id)).toBe(false);
    expect(await m.answer(id, [[1]], undefined, ['ignored'])).toBe(true);
    expect(h.answered[0]?.[1]).toEqual(['2', confirmKey('B')]);
  });
});
