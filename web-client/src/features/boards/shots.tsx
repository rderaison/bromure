// Offscreen fixtures for the boards (`?shot=<name>`, builds with
// VITE_BOARD_SHOTS=1 only): the same demo data as the macOS
// AutomationHubPreview.swift, mounted with no host, so a web render can be
// set beside `bromure-ac __shot-ui <name>`. Never in a release bundle.

import React from 'react';
import type { RemoteHost } from '../../core/remote/host';
import type { RemoteState } from '../../core/remote/types';
import { MenuHost } from '../../ui/kit';
import { HostCtxProvider } from '../../app/hostContext';
import { WindowHost } from '../../app/windows';
import { AutomationHubView } from './AutomationHub';
import { TaskBoardView } from './TaskBoard';
import { TaskEditorSheet, AssignTaskSheet, TaskAnswerSheet } from './TaskSheets';
import { TaskReviewView } from './TaskReview';
import type { CodingTask, Choices } from './model';

const iso = (hoursAgo: number) => new Date(Date.now() - hoursAgo * 3600_000).toISOString().replace(/\.\d+Z$/, 'Z');
let n = 0;
const id = () => `00000000-0000-4000-8000-${String(++n).padStart(12, '0')}`;

function fakeHost(state: RemoteState): RemoteHost {
  const base: any = { state, target: { id: 'shot', name: 'Shot' }, onState: () => () => {}, send: () => {}, refreshSoon: () => {},
    // No attachments unless /state says so (the macOS preview's editor has none).
    request: async (_m: string, p: string) => {
      if (/\/attachments/.test(p) && !(state as any).taskAttachments) throw new Error('unknown action');
      return { ok: true };
    } };
  return new Proxy(base, { get: (o, k) => (k in o ? o[k] : () => {}) }) as RemoteHost;
}

function fixture(): RemoteState {
  const ws1 = id(), ws2 = id();
  const store = { id: id(), repo: 'acme/storefront', profileID: ws1, enabled: true, scans: ['fullScan', 'commits', 'pullRequests'], scheduledScope: 'newCommits', automationIDs: {} as Record<string, string> };
  const pay = { id: id(), repo: 'acme/payments-api', profileID: ws2, enabled: true, scans: ['fullScan', 'pullRequests'], scheduledScope: 'baseline', automationIDs: {} as Record<string, string> };
  const autos: any[] = [];
  const scanName: Record<string, string> = { fullScan: 'Full scan', commits: 'Commits', pullRequests: 'Pull requests' };
  for (const scan of ['fullScan', 'commits', 'pullRequests']) for (const w of [store, pay]) {
    if (!w.scans.includes(scan)) continue;
    // RepoWatchEngine.automation(for:): a scheduled scan of new commits only is "New commits".
    const a = { id: id(), name: `${w.repo.split('/')[1]} · ${scan === 'fullScan' && w.scheduledScope === 'newCommits' ? 'New commits' : scanName[scan]}`, profileID: w.profileID, enabled: true,
      trigger: scan === 'fullScan' ? 'schedule' : scan === 'commits' ? 'githubCommit' : 'githubPullRequest', githubRepo: w.repo,
      frequency: 'weekly', weekday: 2, hour: 3, minute: 0, intervalMinutes: 60, prompt: '', repoPath: '~', tool: 'claude', createdAt: iso(200) };
    autos.push(a); w.automationIDs[scan] = a.id;
  }
  const nightly = { id: id(), name: 'Dependency digest', profileID: ws1, enabled: true, trigger: 'schedule', frequency: 'weekdays', hour: 8, minute: 0, intervalMinutes: 60, prompt: 'Summarize outdated deps', repoPath: '~', tool: 'claude', createdAt: iso(400) };
  const review = { id: id(), name: 'Review new pull requests', profileID: ws1, enabled: true, trigger: 'githubPullRequest', githubRepo: 'acme/storefront', frequency: 'daily', hour: 0, minute: 0, intervalMinutes: 60, prompt: 'Review {{pr.title}} and leave notes', repoPath: '~/storefront', tool: 'claude', createdAt: iso(300) };
  const triage = { id: id(), name: 'Triage Linear bugs', profileID: ws2, enabled: false, trigger: 'linearIssue', linearTeam: 'pay', frequency: 'daily', hour: 0, minute: 0, intervalMinutes: 60, prompt: 'Reproduce and label', repoPath: '~', tool: 'claude', createdAt: iso(350) };
  autos.push(nightly, review, triage);
  const run = (automationID: string, h: number, outcome: string, detail: string, extra: any = {}) => ({ id: id(), automationID, firedAt: iso(h), outcome, detail, ...extra });
  const prReview = run(review.id, 4, 'launched', 'PR #88: Checkout redesign', { branchSlug: 'review-pr88', itemKey: 'pr:88', completedAt: iso(3.8) });
  const fullRun = run(store.automationIDs.fullScan, 26, 'launched', 'storefront-full-scan-260929-0300', { branchSlug: 'storefront-full-scan-260929-0300', completedAt: iso(25) });
  const commitRun = run(store.automationIDs.commits, 3, 'launched', 'Commit 9f2c1ab: Add CSV export to orders', { branchSlug: 'storefront-commits-260930-0612-commit-9f2c1ab', itemKey: 'commit:9f2c1ab', completedAt: iso(2.6) });
  const prRun = run(pay.automationIDs.pullRequests, 1, 'launched', 'PR #412: Refund webhooks', { branchSlug: 'payments-pr412', itemKey: 'pr:412', completedAt: iso(0.7) });
  // As the macOS preview's: no screenedDigest, so no Run Anyway.
  const blocked = run(pay.automationIDs.pullRequests, 5, 'blocked', 'PR #409 — PromptGuard flagged the text as prompt injection', { itemKey: 'pr:409' });
  const digest = run(nightly.id, 10, 'launched', 'dependency-digest-260930-0800', { completedAt: iso(9.8) });
  const runs = [prReview, digest, fullRun, blocked, commitRun, prRun];
  const findings: any[] = [];
  const add = (title: string, severity: string, category: string, cwe: string | null, file: string, line: number, w: typeof store, r: any, o: { seen?: number; age: number; status?: string; summary?: string; taskID?: string; evidence?: string; recommendation?: string }) => {
    const f = { id: id(), title, severity, category, cwe, file, line, repo: w.repo, profileID: w.profileID, watchID: w.id, runIDs: [r.id], commit: '9f2c1ab4e0',
      summary: o.summary ?? 'The value flows from the request into the sink without validation.', seenCount: o.seen ?? 1, status: o.status ?? 'new',
      firstSeenAt: iso(o.age + (o.seen ?? 1) * 30), lastSeenAt: iso(o.age), taskID: o.taskID, evidence: o.evidence, recommendation: o.recommendation };
    findings.unshift(f); return f; // FindingStore.ingest inserts at the front
  };
  add('SQL injection in order search', 'critical', 'security', 'CWE-89', 'src/orders/search.ts', 48, store, commitRun, { seen: 3, age: 2.6,
    summary: "`GET /api/orders?q=` builds its `WHERE` clause by concatenating `q` into the query string. Any authenticated customer can read **every** order, including other customers' addresses, and the same injection point allows `UNION` reads of the `users` table.",
    evidence: "const rows = await db.query(\n  `SELECT * FROM orders WHERE customer_id = ${user.id} AND note LIKE '%${q}%'`\n);",
    recommendation: "Use a parameterized query (`db.query(sql, [user.id, `%${q}%`])`) and add a test that a `'` in `q` returns no extra rows." });
  const task = { id: id(), title: 'Fix: Stripe webhook signature not verified', details: '', stage: 'testing', profileID: ws2, repoPath: '~', tool: 'claude', comments: [], createdAt: iso(1) };
  add('Stripe webhook signature not verified', 'high', 'security', 'CWE-345', 'src/payments/webhook.ts', 12, pay, prRun, { age: 0.7, status: 'inReview', taskID: task.id });
  add('Open redirect after login', 'high', 'security', 'CWE-601', 'src/auth/callback.ts', 77, store, fullRun, { seen: 2, age: 25 });
  add('Session cookie missing Secure flag', 'medium', 'security', 'CWE-614', 'src/server/session.ts', 20, store, fullRun, { age: 25, status: 'triaged' });
  add('Race on inventory decrement allows overselling', 'medium', 'bug', null, 'src/inventory/reserve.ts', 131, store, fullRun, { age: 25, status: 'inProgress' });
  add('Unbounded retry loop on refund failures', 'low', 'bug', null, 'src/payments/refund.ts', 64, pay, prRun, { age: 0.7 });
  add('Hardcoded test API key in fixtures', 'low', 'security', 'CWE-798', 'test/fixtures/stripe.ts', 3, pay, prRun, { age: 30, status: 'dismissed' });
  ['Path traversal in invoice download', 'XSS in product review body', 'JWT accepted with alg=none', 'Missing rate limit on password reset'].forEach((t, i) =>
    add(t, i === 2 ? 'critical' : 'high', 'security', null, `src/legacy/${i}.ts`, 10 + i, store, fullRun, { age: 200 + i * 20, status: 'fixed' }));
  add('Debug endpoint exposed in production', 'medium', 'security', 'CWE-489', 'src/routes/debug.ts', 5, store, fullRun, { age: 25, status: 'duplicate' });
  const sess = (nickname: string, title: string, profileID: string) => ({ id: id(), nickname, title, profileID, tool: 'claude' });
  return {
    workspaces: [{ id: ws1, name: 'Platform', accentHex: '#3B82F6', tool: 'claude' }, { id: ws2, name: 'Payments', accentHex: '#10B981', tool: 'claude' }],
    agentSessions: [sess('hotfixes', 'Checkout hotfixes', ws1), sess('refunds', 'Refund flow', ws2)],
    agentRooms: [{ id: id(), name: 'payments' }],
    automations: { automations: autos, runs, findings, watches: [store, pay],
      nextFires: { [nightly.id]: iso(-16), [store.automationIDs.fullScan]: iso(-96), [pay.automationIDs.fullScan]: iso(-48) } },
    tasks: { tasks: [task] },
  } as any;
}

/** The coding board with every card state the catalogue's Task board
 *  entries touch (web-only: no macOS offscreen render of the board). */
function taskFixture(st: any): any {
  const ws = st.workspaces[0].id, s0 = st.agentSessions[0];
  const t = (title: string, stage: string, extra: any = {}) => ({ id: id(), title, details: '', stage, profileID: ws, repoPath: '~/storefront', tool: 'claude', comments: [], createdAt: iso(5), ...extra });
  const tasks = [
    t('Checkout button misaligned on Safari', 'backlog', { details: 'On Safari 19 the **Pay** button drops below the total.', attachments: [{ id: id(), name: 'safari.png', size: 120_000, isImage: true }, { id: id(), name: 'repro.md', size: 900, isImage: false }] }),
    t('Rename the refund webhook', 'backlog', { interruptedAt: iso(1), interruptedFrom: '@refunds' }),
    t('Fix the CSV export encoding', 'inProgress', { assignment: { kind: 'session', id: s0.id, label: '@hotfixes' }, delegationID: id(), startedAt: iso(2) }),
    t('Add retries to the mailer', 'inProgress', { startedAt: iso(3), turnEndedAt: iso(0.5), branch: 'wt/mailer-retries', branchSlug: 'mailer-retries' }),
    t('Bump the payment SDK', 'testing', { assignment: { kind: 'session', id: s0.id, label: '@hotfixes' }, delegationID: id(), branch: 'wt/sdk', worktreeDir: '/x', codeChanges: 3,
      landing: { mode: 'merge', target: 'main', phase: 'needsYou', detail: '@hotfixes asks: the lockfile conflicts with main. Keep ours or regenerate it?' }, pendingQuestion: 'The lockfile conflicts with main. Keep ours or regenerate it?', pendingAskID: id() }),
    t('Drop the legacy cart', 'done', { completion: { merged: { target: 'main', verified: true } }, checkoutRemoved: true, completedAt: iso(1) }),
  ];
  return { ...st, tasks: { tasks }, taskAttachments: true };
}

/** The Checking step's Review cards: one per phase, one never checked, and
 *  a phase this client doesn't know (it shows as never checked). */
function checkFixture(st: any): any {
  const ws = st.workspaces[0].id;
  const t = (title: string, extra: any = {}) => ({ id: id(), title, details: '', stage: 'testing', profileID: ws, repoPath: '~/storefront', tool: 'claude', comments: [],
    createdAt: iso(5), testingAt: iso(0.4), branch: 'wt/' + title.toLowerCase().replace(/\W+/g, '-'), branchSlug: 'x', worktreeDir: '/x', codeChanges: 4, ...extra });
  const check = (phase: string, checker: string, summary?: string, sentBack = 0) => ({ phase, runID: id(), checker, startedAt: iso(0.3), endedAt: phase === 'running' ? undefined : iso(0.1), sentBack, summary });
  const tasks = [
    t('Add CSV export to orders', { check: check('running', 'codex') }),
    t('Paginate the refunds list', { check: check('passed', 'codex', 'All 214 tests pass; the change does what the brief asks.') }),
    t('Fix the Safari checkout layout', { check: check('failed', 'codex', 'The fix works in Safari but breaks the iPad layout: the total wraps under the button.', 2),
      comments: [{ id: id(), text: 'The total wraps under the Pay button at 768 px.', file: 'src/checkout/Pay.tsx', line: 41, fromCheck: true, createdAt: iso(0.1) }] }),
    t('Rename the refund webhook', { check: check('unfinished', 'kimi', 'The check took more than 45 minutes and was stopped.') }),
    t('Bump the payment SDK'),
    t('Cache the shipping rates', { check: check('reviewing', 'codex') }),
  ];
  // A host that can check says so in each workspace row (resolved).
  return { ...st, workspaces: st.workspaces.map((w: any) => ({ ...w, taskCheck: true })), tasks: { tasks } };
}

/** Budgets, as the Mac's `__shot-ui task-cards`: one at each stage. */
function budgetFixture(st: any): any {
  const ws = { id: id(), name: 'web', accentHex: '#3B82F6', tool: 'claude', taskCheck: false,
    taskModels: { claude: { small: 'haiku', medium: 'sonnet', large: 'opus' }, codex: { small: '', medium: '', large: '' } },
    taskModelOptions: [{ place: 'server', name: 'Custom server', models: ['qwen3-coder:30b', 'glm-5-air'] }, { place: 'openrouter', name: 'OpenRouter', models: ['z-ai/glm-5'] }] };
  const vm = { id: ws.id, state: 'running', tabs: [] as any[] };
  const sessions: any[] = [];
  const priced = (output: number, dollars: number) => ({ usage: { input: 0, output, cacheRead: 0, cacheWrite: 0, cacheWriteLong: 0 }, dollars, unpricedTokens: 0 });
  const t = (title: string, stage: string, extra: any = {}, agent = 'working') => {
    const tid = id(), sid = id(), index = sessions.length + 1;
    if (stage === 'inProgress') { sessions.push({ id: sid, profileID: ws.id, tool: 'claude', windowIndex: index, title }); vm.tabs.push({ index, agentStatus: agent }); }
    return { id: tid, title, details: '', stage, profileID: ws.id, repoPath: '~', tool: 'claude', comments: [], createdAt: iso(0), startedAt: iso(25 / 60),
      sessionID: stage === 'inProgress' ? sid : undefined, branch: 'wt/x' + index, branchSlug: 'x' + index, worktreeDir: '/x', codeChanges: 2, ...extra };
  };
  const tasks = [
    t('Add CSV export to the reports page', 'inProgress', { budget: { dollars: 5, spend: priced(62_000, 1.24), conversations: [] } }),
    t('Move the job queue to the new scheduler', 'inProgress', { budget: { dollars: 5, spend: priced(216_000, 4.32), conversations: [] } }),
    t('Rewrite the onboarding e-mails', 'inProgress', { budget: { dollars: 5, spend: priced(253_000, 5.06), conversations: [], stoppedAt: iso(0.1) } }, 'idle'),
    t('Translate the help pages', 'inProgress', { budget: { dollars: 2, spend: { usage: { input: 0, output: 480_000, cacheRead: 0, cacheWrite: 0 }, dollars: 0, unpricedTokens: 480_000 }, conversations: [] } }),
    t('Tidy the release scripts', 'inProgress', { budget: { dollars: 2, spend: priced(0, 0), conversations: [], uncounted: true } }),
    t('Fix the login redirect', 'testing', { budget: { dollars: 5, spend: priced(90_000, 1.8), conversations: [] },
      check: { phase: 'passed', runID: id(), checker: 'codex', startedAt: iso(0.2), endedAt: iso(0.1), sentBack: 0 } }),
    t('Cache the search results', 'testing', { check: { phase: 'running', runID: id(), checker: 'codex', startedAt: iso(0.1), sentBack: 0 } }),
    t('Speed up the nightly import', 'testing', { size: 'medium', launchedModel: 'sonnet',
      check: { phase: 'failed', runID: id(), checker: 'codex', startedAt: iso(0.2), endedAt: iso(0.1), sentBack: 2 } }),
  ];
  return { ...st, taskBudgets: true, workspaces: [ws], vms: [vm], agentSessions: sessions, tasks: { tasks } };
}

const CHOICES: Choices = {
  sessions: [{ id: id(), label: '@api-refactor', workspace: 'Platform', busy: true }, { id: id(), label: '@hotfixes', workspace: 'Platform', busy: false }, { id: id(), label: '@refunds', workspace: 'Payments', busy: false }],
  rooms: [{ id: id(), name: 'payments' }],
};

export function BoardShot({ name }: { name: string }) {
  const st = fixture() as any;
  const findings = st.automations.findings as any[];
  // The Mac renders into a titled, full-size-content window: its content
  // sits under a 32 pt titlebar inset (the backdrop runs under it), and a
  // sheet is drawn flat at the window's origin, on the window color.
  const isSheet = /^(hub-task-editor|hub-assign|task-answer|task-editor-files)$/.test(name);
  const frame = isSheet
    ? `body{background:var(--shot-window)}:root{--shot-window:#fff}:root[data-theme="dark"]{--shot-window:#101319}
       .sheet-backdrop{background:transparent;justify-content:flex-start}
       .sheet{margin-top:32px;max-height:none;border-radius:0;box-shadow:none;background:var(--shot-window)}
       .bx-te{height:calc(100vh - 32px)}`
    : `.bd-board>.bd-header-wrap{margin-top:32px}`;
  const wrap = (host: RemoteHost, child: React.ReactNode) => (
    <MenuHost><HostCtxProvider host={host}><WindowHost><style>{frame}</style><div style={{ position: 'fixed', inset: 0, display: 'flex' }}>{child}</div></WindowHost></HostCtxProvider></MenuHost>
  );
  if (name === 'hub-task-editor' || name === 'hub-assign' || name === 'task-answer' || name === 'task-editor-files') {
    const host = fakeHost(st);
    const task: CodingTask = { id: id(), title: 'Checkout button misaligned on Safari', details: 'On Safari 19 the **Pay** button drops below the total.\n\n- Repro: iPhone width\n- Expected: inline',
      stage: 'backlog', profileID: st.workspaces[0].id, repoPath: '~/storefront', tool: 'claude', comments: [], createdAt: iso(0), assignment: { kind: 'session', id: CHOICES.sessions[1].id, label: '@hotfixes' } } as any;
    if (name === 'task-editor-files') (task as any).attachments = [{ id: id(), name: 'safari-19-checkout.png', size: 482_133, isImage: true }, { id: id(), name: 'repro-steps.md', size: 1_204, isImage: false }];
    const sheet = name === 'hub-assign'
      ? <AssignTaskSheet task={{ ...task, assignment: undefined }} choices={CHOICES} finishWithPR={false} setFinishWithPR={() => {}} onPick={() => {}} onCancel={() => {}} />
      : name === 'task-answer'
        ? <TaskAnswerSheet host={host} task={{ ...task, pendingQuestion: 'Keep the **old** layout on iPad, or apply the fix there too?', pendingAskID: 'a' }} onClose={() => {}} />
        : <TaskEditorSheet host={host} st={{ ...st, taskAttachments: name === 'task-editor-files' }} task={task} isNew={name === 'hub-task-editor'} siblings={[]} choices={CHOICES}
                           onSave={() => {}} onPlan={() => {}} onDelete={() => {}} onCancel={() => {}} />;
    return wrap(host, sheet);
  }
  if (name === 'task-budgets') { const host = fakeHost(budgetFixture(st)); return wrap(host, <TaskBoardView host={host} />); }
  if (name === 'task-editor-budget') {
    const cs = budgetFixture(st), task = { ...cs.tasks.tasks[0], stage: 'backlog', budget: { dollars: 7.5, spend: { dollars: 0 } }, tool: 'omp', model: '@server:qwen3-coder:30b', lead: { tool: 'claude', size: 'large', helpers: 3 } };
    const host = fakeHost(cs);
    return wrap(host, <><style>{`body{background:var(--shot-window)}:root{--shot-window:#fff}:root[data-theme="dark"]{--shot-window:#101319}
       .sheet-backdrop{background:transparent;justify-content:flex-start}
       .sheet{margin-top:32px;max-height:none;border-radius:0;box-shadow:none;background:var(--shot-window)}
       .bx-te{height:calc(100vh - 32px)}`}</style>
      <TaskEditorSheet host={host} st={cs} task={task} isNew={false} siblings={[]} choices={CHOICES} onSave={() => {}} onPlan={() => {}} onDelete={() => {}} onCancel={() => {}} /></>);
  }
  if (name === 'task-checks') { const host = fakeHost(checkFixture(st)); return wrap(host, <TaskBoardView host={host} />); }
  if (name === 'task-check-review') {
    const cs = checkFixture(st), task = cs.tasks.tasks[2];
    task.comments = [
      { id: id(), text: 'The total wraps under the Pay button at 768 px: src/checkout/Pay.tsx:41.', fromCheck: true, createdAt: iso(0.1) },
      { id: id(), text: 'test/checkout.spec.ts has no case for the iPad width.', fromCheck: true, createdAt: iso(0.1) },
      { id: id(), text: 'Keep the old button colour.', createdAt: iso(0.05) },
    ];
    const host = fakeHost(cs);
    return wrap(host, <div style={{ display: 'flex', flex: 1, flexDirection: 'column', paddingTop: 32 }}><TaskReviewView host={host} id={task.id} close={() => {}} /></div>);
  }
  if (name === 'task-editor-check') {
    const cs = checkFixture(st), task = cs.tasks.tasks[4];
    const host = fakeHost(cs);
    return wrap(host, <><style>{`body{background:var(--shot-window)}:root{--shot-window:#fff}:root[data-theme="dark"]{--shot-window:#101319}
       .sheet-backdrop{background:transparent;justify-content:flex-start}
       .sheet{margin-top:32px;max-height:none;border-radius:0;box-shadow:none;background:var(--shot-window)}
       .bx-te{height:calc(100vh - 32px)}`}</style>
      <TaskEditorSheet host={host} st={cs} task={task} isNew={false} siblings={[]} choices={CHOICES} onSave={() => {}} onPlan={() => {}} onDelete={() => {}} onCancel={() => {}} /></>);
  }
  if (name === 'tasks') { const host = fakeHost(taskFixture(st)); return wrap(host, <TaskBoardView host={host} />); }
  const host = fakeHost(st);
  const sqli = findings.find(f => f.title.startsWith('SQL injection'))?.id;
  // hub-findings-bulk: the macOS preview ticks three open findings.
  const ticked = ['Race on inventory', 'Session cookie', 'Unbounded retry'].map(p => findings.find(f => f.title.startsWith(p))!.id);
  return wrap(host, (
    <AutomationHubView host={host} initialTab={name === 'hub-board' || name === 'hub-runs' ? 'runs' : 'security'}
                       initialSecTab="findings" initialQuery={name === 'hub-findings' ? { selected: sqli } : undefined}
                       initialChecked={name === 'hub-findings-bulk' ? ticked : undefined} />
  ));
}
