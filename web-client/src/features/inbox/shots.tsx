// `?shot=inbox[-question|-approval|-turn|-consent|-zero]`: the decisions
// inbox over a fixture — sessions in every state, a board task's question,
// a supply-chain consent — no server. A port of DecisionInboxPreview.swift,
// so the web and Mac renders show the same data.

import React, { useEffect, useMemo, useSyncExternalStore } from 'react';
import type { AgentSession } from '../../core/remote/types';
import type { CodingTask } from '../boards/model';
import type { TranscriptItem } from '../stage/transcript/types';
import { appearance } from '../../app/appearance';
import { SF } from '../../ui/icons';
import { modKey } from '../../platform';
import { DecisionInboxModel, memoryStore, type DecisionConsent, type DecisionInboxHost, type SessionBucket } from './model';
import { DecisionInboxView, InboxNavRow } from './InboxView';

class PreviewHost implements DecisionInboxHost {
  ss: AgentSession[] = [];
  buckets = new Map<string, SessionBucket>();
  transcripts = new Map<string, TranscriptItem[]>();
  screens = new Map<string, string>();
  ts: CodingTask[] = [];
  cs: DecisionConsent[] = [];
  names = new Map<string, string>();
  replies = new Map<string, string>();
  sessions() { return this.ss; }
  bucket(s: AgentSession) { return this.buckets.get(s.id) ?? 'idle'; }
  workspaceName(id: string) { return this.names.get(id) ?? ''; }
  tasks() { return this.ts; }
  consents() { return this.cs; }
  lastReply(id: string) { return this.replies.get(id); }
  async transcript(s: AgentSession) { return this.transcripts.get(s.id) ?? []; }
  async screen(s: AgentSession) { return this.screens.get(s.id) ?? null; }
  async send() {}
  async pressKeys() {}
  async answerQuestions() {}
  markRead() {}
  async answerTask() { return true; }
  answerConsent() { return true; }
  openChat() {}
  openTask() {}
}

let n = 0;
const id = () => `00000000-0000-4000-8000-${String(++n).padStart(12, '0')}`;

export function inboxFixture(empty: boolean) {
  const h = new PreviewHost();
  const ids = { question: '', approval: '', turn: '', consent: '', rich: '' };
  const api = id(), web = id(), infra = id();
  h.names.set(api, 'api'); h.names.set(web, 'web'); h.names.set(infra, 'infra');
  const now = Date.now();
  const session = (title: string, tool: string, ws: string, bucket: SessionBucket, ago: number, unread = false): AgentSession => {
    const s: AgentSession = { id: id(), profileID: ws, tool, title, activeAt: new Date(now - ago * 1000).toISOString(), replies: unread ? 3 : 2, readReplies: 2 };
    h.buckets.set(s.id, bucket);
    h.ss.push(s);
    return s;
  };
  let seq = 0;
  const say = (text: string, ago: number): TranscriptItem => ({ id: 'a' + ++seq, kind: { t: 'assistantText', text }, timestamp: now - ago * 1000 });
  const user = (text: string, ago: number): TranscriptItem => ({ id: 'u' + ++seq, kind: { t: 'userText', text }, timestamp: now - ago * 1000 });

  // Always some work going on.
  session('Index the audit log by tenant', 'codex', infra, 'working', 40);
  session('Port the billing cron to Temporal', 'claude', api, 'working', 300);
  session('Fix flaky checkout e2e', 'omp', web, 'working', 900);
  const docs = session('Refresh the API reference', 'hermes', web, 'idle', 7200);
  h.replies.set(docs.id, 'The reference is regenerated from the OpenAPI spec; 14 endpoints gained examples.');
  if (empty) return { h, ids };

  const q = session('Payment webhook retries', 'claude', api, 'needsYou', 120, true);
  q.nickname = 'payments';
  ids.question = q.id;
  h.transcripts.set(q.id, [
    user('The Stripe webhook drops events when our DB is slow. Make it resilient.', 1800),
    say("I'll wrap the handler in an idempotent retry and move the work off the request path.", 1700),
    user('Sounds good — keep it simple, no new infra.', 1600),
    say('Done: events are written to an outbox table first, then processed by a worker with exponential backoff. Duplicate deliveries are dropped by event id.\n\nOne decision before I wire the worker: **how long should we keep retrying a failing event?**', 130),
    { id: 'q1', timestamp: now - 120_000, kind: { t: 'question', q: {
      question: 'How long should a failing webhook event keep retrying?', header: 'Retry window', multiSelect: false,
      options: [
        { label: '1 hour', description: 'Fast feedback; a longer outage loses events to the dead-letter table.' },
        { label: '24 hours (Recommended)', description: "Matches Stripe's own redelivery window." },
        { label: '72 hours', description: 'Survives a long weekend outage; more stale work on recovery.' },
      ] } } } as TranscriptItem,
  ]);

  const a = session('Migrate users to the new schema', 'claude', infra, 'needsYou', 300, true);
  a.awaitingAnswer = true;
  ids.approval = a.id;
  h.transcripts.set(a.id, [
    user('Ship the users schema migration to staging.', 2400),
    say('Migration 0042 is written and passes locally. I need to run it against staging.', 320),
  ]);
  h.screens.set(a.id, [
    '╭──────────────────────────────────────────────────────────────────────╮',
    '│ Bash command                                                         │',
    '│                                                                      │',
    '│   psql "$STAGING_DATABASE_URL" -f migrations/0042_users_split.sql    │',
    '│   Apply migration 0042 to staging                                    │',
    '│                                                                      │',
    '│ Do you want to proceed?                                              │',
    '│ ❯ 1. Yes                                                             │',
    "│   2. Yes, and don't ask again for psql commands in /home/ubuntu/api  │",
    '│   3. No, and tell Claude what to do differently (esc)                │',
    '╰──────────────────────────────────────────────────────────────────────╯',
  ].join('\n'));

  const t = session('Landing page hero copy', 'kimi', web, 'idle', 600, true);
  ids.turn = t.id;
  h.transcripts.set(t.id, [
    user('Rewrite the hero section: shorter, and lead with the security story.', 3000),
    say([
      'I rewrote the hero and pushed it to `feat/hero-copy`.',
      '',
      '- **Headline:** "Every agent in its own sandbox."',
      '- **Subhead:** cut from 41 to 18 words; leads with isolation, then speed.',
      '- **CTA:** "Start free" stays, the secondary link now goes to the security page.',
      '',
      'Preview is live at the branch URL. Want me to open the pull request?',
    ].join('\n'), 600),
  ]);
  h.replies.set(t.id, 'I rewrote the hero and pushed it to feat/hero-copy.');

  const r = session('Speed up the slow endpoints', 'claude', api, 'idle', 700, true);
  ids.rich = r.id;
  h.transcripts.set(r.id, [
    user('Find out why the API is slow and fix the worst of it.', 3200),
    { id: 'chart', kind: { t: 'toolUse', name: 'mcp__display__show_chart', summary: '', detail: "{\"title\":\"p95 latency\",\"spec\":{\"data\":{\"values\":[{\"e\":\"/orders\",\"w\":\"Before\",\"ms\":840},{\"e\":\"/orders\",\"w\":\"After\",\"ms\":95},{\"e\":\"/invoices\",\"w\":\"Before\",\"ms\":610},{\"e\":\"/invoices\",\"w\":\"After\",\"ms\":120},{\"e\":\"/search\",\"w\":\"Before\",\"ms\":1200},{\"e\":\"/search\",\"w\":\"After\",\"ms\":1150}]},\"mark\":\"bar\",\"height\":180,\"encoding\":{\"x\":{\"field\":\"e\",\"type\":\"nominal\",\"title\":null,\"axis\":{\"labelAngle\":0}},\"xOffset\":{\"field\":\"w\",\"sort\":[\"Before\",\"After\"]},\"y\":{\"field\":\"ms\",\"type\":\"quantitative\",\"title\":\"ms\"},\"color\":{\"field\":\"w\",\"type\":\"nominal\",\"sort\":[\"Before\",\"After\"],\"title\":null}}}}" }, timestamp: now - 710_000 },
    say("I profiled the three slow endpoints and shipped the index.\n\n| Endpoint | Before | After |\n| :-- | --: | --: |\n| `/orders` | 840 ms | **95 ms** |\n| `/invoices` | 610 ms | **120 ms** |\n| `/search` | 1,200 ms | 1,150 ms |\n\n`/search` barely moved, because it never reaches the index:\n\n```mermaid\nflowchart LR\n  A[Request] --> B{Has filters?}\n  B -- yes --> C[(Index)]\n  B -- no --> D[Full scan]\n```\n\nWant me to rewrite the unfiltered search next?", 700),
  ]);
  h.replies.set(r.id, 'I profiled the three slow endpoints and shipped the index.');

  const f = session('Nightly e2e suite', 'codex', web, 'needsYou', 1500);
  f.providerError = 'quota';

  h.ts = [{
    id: id(), title: 'Dark mode for settings', profileID: api, stage: 'inProgress', branchSlug: 'dark-mode',
    createdAt: new Date(now - 3600_000).toISOString(), updatedAt: new Date(now - 900_000).toISOString(),
    pendingQuestion: 'Should the theme follow the OS by default, or start in light mode and let users opt in?', pendingAskID: id(),
  } as CodingTask];

  ids.consent = id();
  h.cs = [{
    id: ids.consent, profileID: web, title: 'Install left-pad 9.0.1?',
    message: 'An agent in “web” wants to install left-pad 9.0.1, published 3 hours ago. Bromure holds packages younger than 12 hours: they haven\'t had time to be checked for malware.',
    choices: ['Allow once', "Don't allow"], denyIndex: 1, deadline: now + 95_000, askedAt: now - 25_000,
  }];
  return { h, ids };
}

export function InboxShot({ which }: { which: string }) {
  useSyncExternalStore(appearance.subscribe, appearance.effective);
  const model = useMemo(() => {
    const { h, ids } = inboxFixture(which === 'inbox-zero');
    const m = new DecisionInboxModel(h, memoryStore());
    m.refresh();
    const open = { 'inbox-question': 's:' + ids.question, 'inbox-approval': 's:' + ids.approval,
      'inbox-turn': 's:' + ids.turn, 'inbox-rich': 's:' + ids.rich, 'inbox-consent': 'c:' + ids.consent }[which];
    void (async () => {
      for (const d of [...m.needsYou]) await m.load(d.id);
      if (open) m.open(open);
      // The reader focuses its composer on open, but an offscreen shot window never
      // holds focus, so the focused look the Mac's shot has is raised by hand.
      if (which === 'inbox-turn') setTimeout(() => document.querySelector('.ib-composer textarea')
        ?.dispatchEvent(new FocusEvent('focusin', { bubbles: true })), 300);
    })();
    return m;
  }, [which]);
  useEffect(() => () => model.stop(), [model]);
  return (
    <div style={{ display: 'flex', width: '100vw', height: '100vh', background: 'var(--ac-canvas)' }}>
      <div style={{ width: 250, padding: '44px 10px 0', paddingTop: 76, boxSizing: 'border-box', background: 'var(--ac-sidebar)', display: 'flex', flexDirection: 'column', gap: 10 }}>
        <div style={{ display: 'flex', alignItems: 'center', gap: 6, height: 32, padding: '0 12px', borderRadius: 8, background: 'var(--accent)', color: '#fff' }}>
          <SF name="plus" size={12} weight={700} />
          <span style={{ fontSize: 13, fontWeight: 600 }}>New session</span>
          <span style={{ flex: 1 }} />
          <span style={{ fontSize: 11, opacity: 0.7 }}>{modKey}N</span>
        </div>
        <InboxNavRow model={model} selected onShow={() => {}} />
      </div>
      <div style={{ width: 1, marginTop: 32, background: 'var(--ac-hairline)' }} />
      <div style={{ flex: 1, minWidth: 0, paddingTop: 32, boxSizing: 'border-box' }}><DecisionInboxView model={model} /></div>
    </div>
  );
}
