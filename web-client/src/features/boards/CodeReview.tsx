// The Automations hub's Code Review tab — Overview and Findings — ported
// from AutomationHubView.swift (HubOverviewTab, HubPipelineCard +
// PipelineBand, HubFindingsTab + HubFindingsFlow, FindingsList,
// FindingDetailPanel). Same sections, same charts, same verbs.

import { useMonoTrack } from '../../ui/monoTrack';
import { WrenchScrewdriverGlyph, ChevronDownGlyph, RingGlyph, PaperplaneFillGlyph } from './glyphs';
import React, { useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import type { RemoteState } from '../../core/remote/types';
import { SF } from '../../ui/icons';
import { Button, PopUp, SearchField, cx, useMenu, type MenuItem } from '../../ui/kit';
import { type Run, automationsOf, runsOf, classify, liveRunTab, outcomeGlyph, outcomeTint, relNamed, dateTime, tasksOf, type CodingTask } from './model';
import { MiniSpinner, confirm } from './kanban';
import { Markdown } from './Markdown';
import { requestResending } from './resend';
import { canRunAnyway, RUN_ANYWAY_HELP } from './runAnyway';
import { type HandOverReply, Tally, handable, triage, gate, partialText, range, selectionAfterChange, ticksShown, tickAllState } from './findingsBulk';
import { isMod } from '../../platform';
import { isArchived, isDeleted, isSwitchboard } from '../sidebar/model';

// ── Vocabulary (RepoFinding.Severity / .Status) ──────────────────────────

export const SEVERITIES = ['critical', 'high', 'medium', 'low', 'info'] as const;
export const STATUSES = ['new', 'triaged', 'inProgress', 'inReview', 'fixed', 'duplicate', 'dismissed'] as const;
export const PIPELINE = ['new', 'triaged', 'inProgress', 'inReview', 'fixed'] as const;
export const sevTint = (s: string) => ({ critical: 'var(--red)', high: 'var(--orange)', medium: 'var(--yellow)', low: 'var(--blue)', info: 'var(--gray)' } as Record<string, string>)[s] ?? 'var(--gray)';
export const sevName = (s: string) => s ? s[0].toUpperCase() + s.slice(1) : '';
export const statusName = (s: string) => ({ new: 'New', triaged: 'Backlog', inProgress: 'In progress', inReview: 'In review', fixed: 'Fixed', duplicate: 'Duplicate', dismissed: 'Dismissed' } as Record<string, string>)[s] ?? s;
export const statusTint = (s: string) => ({ new: 'var(--label-secondary)', triaged: 'var(--gray)', inProgress: 'var(--blue)', inReview: 'var(--purple)', fixed: 'var(--green)' } as Record<string, string>)[s] ?? 'var(--label-secondary)';
export const isOpen = (s: string) => ['new', 'triaged', 'inProgress', 'inReview'].includes(s);
/** RepoFinding.Status.bandColor: [color, opacity]. */
const band = (s: string): [string, number] => ({ new: ['var(--gray)', 0.45], triaged: ['var(--gray)', 0.7], inProgress: ['var(--blue)', 0.75], inReview: ['var(--indigo)', 0.75], fixed: ['var(--green)', 0.75] } as Record<string, [string, number]>)[s] ?? ['var(--gray)', 0.3];
const bandCSS = (s: string) => { const [c, a] = band(s); return `color-mix(in srgb, ${c} ${a * 100}%, transparent)`; };
const categoryName = (c?: string) => ({ security: 'Security', bug: 'Bug', dependency: 'Dependency', quality: 'Quality', other: 'Other' } as Record<string, string>)[c ?? ''] ?? sevName(c ?? '');
const ms = (d?: string) => d ? Date.parse(d) || 0 : 0;

export function location(f: any): string {
  if (!f.file) return '';
  if (f.line == null) return f.file;
  return f.endLine > f.line ? `${f.file}:${f.line}-${f.endLine}` : `${f.file}:${f.line}`;
}
/** Most severe first, then most recently seen. */
export const sortedForTriage = (fs: any[]) => [...fs].sort((a, b) =>
  SEVERITIES.indexOf(a.severity) - SEVERITIES.indexOf(b.severity) || ms(b.lastSeenAt) - ms(a.lastSeenAt));

function stats(findings: any[], now = Date.now()) {
  const byStatus: Record<string, number> = {}, openBySeverity: Record<string, number> = {};
  let open = 0, fixedRecently = 0;
  const cutoff = now - 30 * 86_400_000;
  for (const f of findings) {
    byStatus[f.status] = (byStatus[f.status] ?? 0) + 1;
    if (isOpen(f.status)) { open++; openBySeverity[f.severity] = (openBySeverity[f.severity] ?? 0) + 1; }
    if (f.status === 'fixed' && ms(f.statusChangedAt ?? f.lastSeenAt) >= cutoff) fixedRecently++;
  }
  return { byStatus, openBySeverity, open, fixedRecently, count: (s: string) => byStatus[s] ?? 0 };
}

function useWidth<T extends HTMLElement>(): [React.RefObject<T | null>, number] {
  const ref = useRef<T>(null);
  const [w, setW] = useState(0);
  useLayoutEffect(() => {
    const el = ref.current; if (!el) return;
    const ro = new ResizeObserver(() => setW(el.clientWidth)); ro.observe(el); setW(el.clientWidth);
    return () => ro.disconnect();
  }, []);
  return [ref, w];
}

// ── Shared pieces ────────────────────────────────────────────────────────

export function SeverityBadge({ severity, compact }: { severity: string; compact?: boolean }) {
  return <span className={cx('bx-cr-sev', compact && 'compact', severity === 'medium' && 'medium')} style={{ ['--sev' as any]: sevTint(severity) }}>{sevName(severity)}</span>;
}
export function StatusPill({ status }: { status: string }) {
  return <span className="bx-cr-pill"><span className="dot" style={{ background: statusTint(status) }} />{statusName(status)}</span>;
}
function HubCard({ title, trailing, children }: { title?: string; trailing?: React.ReactNode; children: React.ReactNode }) {
  return (
    <div className="bx-cr-card">
      {(title || trailing) && <div className="bd-hrow"><span className="bx-cr-card-title">{title}</span><span className="spacer" />{trailing}</div>}
      {children}
    </div>
  );
}

/** Every session a finding can go to — PeerMention.candidates over the
 *  non-Switchboard sessions: not deleted, archived or with its folder gone.
 *  All of them (the menu scrolls), sorted and labelled as
 *  SwitchboardRouteItems does:
 *  "@nick — title · workspace", or the title for one with no nickname. */
export function sessionChoices(st: RemoteState): { id: string; label: string; short: string }[] {
  const ws = (id: string) => (st.workspaces ?? []).find(w => w.id === id)?.name ?? '';
  return (st.agentSessions ?? [])
    .filter(s => !isSwitchboard(s) && !isDeleted(s) && !isArchived(s) && (s as any).folderMissing !== true)
    // PeerMention.byName: by the name shown (nickname, else title) in
    // Finder's order ("agent-2" before "agent-10", case aside), then workspace.
    .map(s => ({ s, name: s.nickname || s.title, place: ws(s.profileID) }))
    .sort((a, b) => byName.compare(a.name, b.name) || byName.compare(a.place, b.place))
    .map(({ s, place }) => {
      const at = place ? ' · ' + place : '';
      return s.nickname
        ? { id: s.id, label: `@${s.nickname} — ${s.title}${at}`, short: '@' + s.nickname }
        : { id: s.id, label: s.title + at, short: `“${s.title}”` };
    });
}
const byName = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });

/** Hands a finding over to an agent (fix / Switchboard / a session), with
 *  the flagged-text confirmation — the hub's `fix` / `routeToSwitchboard` /
 *  `askSession` actions. */
export function useFindingActions(host: RemoteHost, st: RemoteState, showFlash: (t: string, e?: boolean) => void) {
  const openMenu = useMenu();
  // `resend`: safe to send twice (a fix's task is started once however many
  // times it's asked; a session's hand-over carries a key, and a resend gets
  // the task the first send queued), so a request that got no answer at all is
  // sent once more. A connection that died while idle (sleep, a network
  // change) is only found out by the request riding it; the resend reconnects.
  /** One hand-over, its answer as a reply (the bulk bar counts them). */
  const reply = async (path: string, body: any, resend = false): Promise<HandOverReply> => {
    try {
      const r = await requestResending(() => host.request<any>('POST', path, body, { allowError: true } as any), resend);
      host.refreshSoon();
      if (r?.flagged) return { kind: 'flagged', warning: r.warning ?? r.error ?? '' };
      if (r?.error) return { kind: 'failed', why: r.error === 'not found' ? 'the server runs an older Bromure — update it to hand findings to a session' : r.error };
      return { kind: 'done' };
    } catch { return { kind: 'failed', why: "the server didn't answer" }; }
  };
  const handOver = async (path: string, body: any, success: string, failure: (why: string) => string, retry: () => void,
                          resend = false) => {
    const r = await reply(path, body, resend);
    if (r.kind === 'flagged') {
      confirm({ title: "This finding's text was flagged",
        message: `The prompt-injection screen flagged it (${r.warning ?? ''}). It came from an agent reading repository content, and the agent you hand it to would read it too. Check it before handing it over.`,
        buttons: [{ label: 'Hand It Over Anyway', role: 'destructive', action: retry }, { label: 'Cancel', role: 'cancel' }] });
    } else if (r.kind === 'failed') showFlash(failure(r.why), true);
    else showFlash(success);
  };
  /** Quiet hand-overs, for the bulk bar: it reports once for the batch. */
  const quiet = {
    fix: (id: string, confirmed: boolean) => reply(`/findings/${seg(id)}/fix`, confirmed ? { confirmed: true } : {}, true),
    route: (id: string, room: string | undefined, confirmed: boolean) => reply(`/findings/${seg(id)}/switchboard`, { ...(room ? { room } : {}), ...(confirmed ? { confirmed: true } : {}) }),
    ask: (id: string, session: string, confirmed: boolean) => reply(`/findings/${seg(id)}/session`, { session, confirmed, handOver: crypto.randomUUID() }, true),
  };
  const fix = (id: string, confirmed = false) => handOver(`/findings/${seg(id)}/fix`, confirmed ? { confirmed: true } : {},
    "Fix started — an agent is working on it in its own branch. It moves to In review when it's ready.", w => `Couldn't start the fix: ${w}`, () => fix(id, true), true);
  const route = (id: string, room?: string, confirmed = false) => handOver(`/findings/${seg(id)}/switchboard`, { ...(room ? { room } : {}), ...(confirmed ? { confirmed: true } : {}) },
    'Asked the Switchboard — it will propose a session and wait for your OK.', w => `Couldn't ask the Switchboard: ${w}`, () => route(id, room, true));
  const ask = (id: string, s: { id: string; label: string }, confirmed = false) => handOver(`/findings/${seg(id)}/session`, { session: s.id, confirmed, handOver: crypto.randomUUID() },
    `Sent to ${s.label} — it works on the fix in its own session.`, w => `Couldn't send it to ${s.label}: ${w}`, () => ask(id, s, true), true);
  const setStatus = (id: string, status: string, note?: string) => host.send('POST', `/findings/${seg(id)}/status`, note ? { status, note } : { status });
  const markDuplicate = (id: string, of: string) => host.send('POST', `/findings/${seg(id)}/duplicate`, { of });
  const deleteFinding = (id: string) => host.send('DELETE', `/findings/${seg(id)}`);
  /** SwitchboardRouteItems: the global Switchboard, each room's, then sessions. */
  const routeItems = (x: any): MenuItem[] => {
    const items: MenuItem[] = [{ label: 'Ask the Switchboard Who Should Fix It', icon: 'person.2.wave.2', action: () => route(x.id) }];
    for (const r of st.agentRooms ?? []) items.push({ label: `Ask #${r.name}'s Switchboard`, icon: 'square.grid.2x2', action: () => route(x.id, r.id) });
    const sessions = sessionChoices(st);
    if (sessions.length) {
      items.push({ separator: true }, { header: 'Ask a session to fix it' });
      for (const c of sessions) items.push({ label: c.label, action: () => ask(x.id, { id: c.id, label: c.short }) });
    }
    return items;
  };
  const fixMenu = (e: React.MouseEvent, x: any) => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(),
    [{ label: 'Start a Fix Session', icon: 'wrench.and.screwdriver', action: () => fix(x.id) }, { separator: true }, ...routeItems(x)]);
  /** FindingTriageItems. */
  const triageItems = (x: any, onOpen?: () => void): MenuItem[] => {
    const items: MenuItem[] = [];
    if (onOpen) items.push({ label: 'Show Details', action: onOpen }, { separator: true });
    if (isOpen(x.status) && !x.taskID) items.push(...routeItems(x), { separator: true });
    if (isOpen(x.status)) {
      if (x.status === 'new') items.push({ label: 'Move to Backlog', action: () => setStatus(x.id, 'triaged') });
      else if (x.status === 'triaged') items.push({ label: 'Mark as New', action: () => setStatus(x.id, 'new') });
      items.push({ label: 'Mark as Fixed', action: () => setStatus(x.id, 'fixed', 'Marked fixed by hand') },
                 { label: 'Dismiss (Not an Issue)', action: () => setStatus(x.id, 'dismissed', 'Dismissed') });
    } else items.push({ label: 'Reopen', action: () => setStatus(x.id, 'new') });
    return items;
  };
  const rowMenu = (e: React.MouseEvent, x: any, onOpen?: () => void) => {
    e.stopPropagation();
    if ('clientX' in e && e.type === 'contextmenu') { e.preventDefault(); openMenu(e, triageItems(x, onOpen)); }
    else openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), triageItems(x));
  };
  return { fix, route, ask, quiet, showFlash, setStatus, markDuplicate, deleteFinding, routeItems, fixMenu, triageItems, rowMenu, openMenu };
}
export type FindingActions = ReturnType<typeof useFindingActions>;

/** FixButton: a split "Fix ⌄" on rows; nothing (a spacer) once a fix runs. */
function FixButton({ f, fa }: { f: any; fa: FindingActions }) {
  if (!(isOpen(f.status) && (!f.taskID || f.status === 'triaged'))) return <span style={{ width: 78, flexShrink: 0 }} />;
  if (f.taskID) return <span className="bx-cr-fixcell"><Button size="small" icon="arrow.clockwise" onClick={e => { e.stopPropagation(); fa.fix(f.id); }}>Retry</Button></span>;
  return (
    <span className="bx-cr-fixcell">
      <span className="bx-cr-split" onClick={e => e.stopPropagation()}>
        <button onClick={() => fa.fix(f.id)}><WrenchScrewdriverGlyph />Fix</button>
        <button className="chev" onClick={e => fa.fixMenu(e, f)}><ChevronDownGlyph /></button>
      </span>
    </span>
  );
}
function RowMenuButton({ f, fa }: { f: any; fa: FindingActions }) {
  return <button className="bx-cr-more" title="Backlog, dismiss, mark fixed…" onClick={e => fa.rowMenu(e, f)}><SF name="ellipsis" size={14} /></button>;
}

// ── Overview ─────────────────────────────────────────────────────────────

export interface FindingsQuery { status: string; severity: string; search: string; selected: string | null }

function StatTile({ value, label, icon, tint, detail, detailTint, chips, onClick }: {
  value: number; label: string; icon: string; tint: string; detail?: string; detailTint?: string; chips?: [string, number][]; onClick: () => void;
}) {
  return (
    <button className="bx-cr-tile" onClick={onClick}>
      <div className="bd-hrow" style={{ alignItems: 'flex-start' }}>
        <span className="bx-cr-tile-n">{value}</span><span className="spacer" />
        <span className="bx-cr-tile-icon" style={{ ['--t' as any]: tint }}><SF name={icon} size={13} weight={600} /></span>
      </div>
      <div className="bx-cr-tile-label">{label}</div>
      <div className="bd-hrow" style={{ gap: 6, minHeight: 18 }}>
        {(chips ?? []).map(([s, n]) => <span key={s} className="bx-cr-chip" style={{ ['--sev' as any]: sevTint(s) }}>{n} {sevName(s)}</span>)}
        {detail && <span style={{ fontSize: 11, color: detailTint ?? 'var(--label-secondary)' }}>{detail}</span>}
      </div>
    </button>
  );
}

/** The remediation pipeline as a band: its height at each stage the
 *  number of findings there (square root, so one finding still shows). */
export function PipelineBand({ counts, colors }: { counts: number[]; colors: string[] }) {
  const id = useRef('pb' + Math.random().toString(36).slice(2)).current;
  const W = 1000, H = 54, n = counts.length;
  if (!n) return null;
  const max = Math.max(...counts, 1), colW = W / n, mid = H / 2;
  const h = (c: number) => c === 0 ? 2 : 6 + (H - 6) * Math.sqrt(c / max);
  const cx_ = counts.map((_, i) => (i + 0.5) * colW), hs = counts.map(h);
  let d = `M0 ${mid - hs[0] / 2} L${cx_[0]} ${mid - hs[0] / 2}`;
  for (let i = 1; i < n; i++) { const m = (cx_[i - 1] + cx_[i]) / 2; d += ` C${m} ${mid - hs[i - 1] / 2} ${m} ${mid - hs[i] / 2} ${cx_[i]} ${mid - hs[i] / 2}`; }
  d += ` L${W} ${mid - hs[n - 1] / 2} L${W} ${mid + hs[n - 1] / 2} L${cx_[n - 1]} ${mid + hs[n - 1] / 2}`;
  for (let i = n - 1; i > 0; i--) { const m = (cx_[i] + cx_[i - 1]) / 2; d += ` C${m} ${mid + hs[i] / 2} ${m} ${mid + hs[i - 1] / 2} ${cx_[i - 1]} ${mid + hs[i - 1] / 2}`; }
  d += ` L0 ${mid + hs[0] / 2} Z`;
  return (
    <svg className="bx-cr-band" viewBox={`0 0 ${W} ${H}`} preserveAspectRatio="none" role="img" aria-label="Findings pipeline">
      <defs>{counts.map((_, i) => <clipPath key={i} id={`${id}-${i}`}><rect x={i * colW} y={0} width={colW} height={H} /></clipPath>)}</defs>
      {counts.map((_, i) => <path key={i} d={d} clipPath={`url(#${id}-${i})`} style={{ fill: colors[i] }} />)}
      {counts.map((_, i) => i > 0 && <line key={'s' + i} x1={i * colW} x2={i * colW} y1={0} y2={H} vectorEffect="non-scaling-stroke" style={{ stroke: 'var(--label)', strokeOpacity: 0.08, strokeWidth: 1 }} />)}
    </svg>
  );
}

function PipelineCard({ findings, repos, repo, setRepo }: { findings: any[]; repos: string[]; repo: string | null; setRepo: (r: string | null) => void }) {
  const s = stats(repo ? findings.filter(f => f.repo === repo) : findings);
  const counts = PIPELINE.map(p => s.count(p));
  return (
    <HubCard title="Pipeline" trailing={repos.length > 1 &&
      <PopUp value={repo ?? ''} onChange={v => setRepo(v || null)} options={[{ value: '', label: 'All repositories' }, ...repos.map(r => ({ value: r, label: r }))]} />}>
      <div className="bd-stack" style={{ gap: 6 }}>
        <div className="bx-cr-stages">{PIPELINE.map((p, i) => <div key={p}><span>{statusName(p)}</span><b>{counts[i]}</b></div>)}</div>
        <PipelineBand counts={counts} colors={PIPELINE.map(bandCSS)} />
        <div className="bx-cr-branches">
          <span><SF name="square.on.square" size={11} />{s.count('duplicate')} duplicate</span>
          <span><SF name="xmark.circle" size={11} />{s.count('dismissed')} dismissed</span>
        </div>
      </div>
    </HubCard>
  );
}

function FindingRow({ f, fa, onOpen }: { f: any; fa: FindingActions; onOpen: () => void }) {
  return (
    <div className="bx-cr-arow" onClick={onOpen} onContextMenu={e => fa.rowMenu(e, f, onOpen)}>
      <span style={{ width: 64, flexShrink: 0 }}><SeverityBadge severity={f.severity} compact /></span>
      <span className="bd-stack" style={{ gap: 2, minWidth: 0 }}>
        <span className="bx-cr-title truncate">{f.title}</span>
        <span className="bx-cr-loc truncate">{[f.repo, location(f)].filter(Boolean).join(' · ')}</span>
      </span>
      <span className="spacer" style={{ minWidth: 8 }} />
      <StatusPill status={f.status} />
      <span className="bx-cr-when" style={{ width: 90 }}>{relNamed(f.lastSeenAt)}</span>
      <FixButton f={f} fa={fa} />
      <RowMenuButton f={f} fa={fa} />
    </div>
  );
}

export function CodeReviewOverview({ st, watches, fa, repo, setRepo, showFindings, showRepositories, showRuns, openRun, acknowledge, runAnyway }: {
  st: RemoteState; watches: any[]; fa: FindingActions; repo: string | null; setRepo: (r: string | null) => void;
  showFindings: (q: Partial<FindingsQuery>, repo?: string | null) => void; showRepositories: () => void; showRuns: () => void;
  openRun: (r: Run) => void; acknowledge: (id: string) => void; runAnyway: (r: Run) => void;
}) {
  const findings = (st.automations?.findings ?? []) as any[];
  const autos = automationsOf(st), runs = runsOf(st);
  const repos = watches.map(w => w.repo as string);
  const picked = repo && repos.includes(repo) ? repo : null;
  const isLive = (r: Run) => !!liveRunTab(r, autos, st);
  const cols = classify(runs, isLive);
  const s = stats(findings);
  const continuous = watches.filter(w => w.enabled && ((w.scans ?? []).includes('commits') || (w.scans ?? []).includes('pullRequests'))).length;
  const idsOf = (ws: any[]) => new Set(ws.flatMap(w => Object.values(w.automationIDs ?? {}) as string[]));
  const pickedIDs = picked ? idsOf(watches.filter(w => w.repo === picked)) : null;
  const inRepo = (rs: Run[]) => pickedIDs ? rs.filter(r => pickedIDs.has(r.automationID)) : rs;
  const open = sortedForTriage((picked ? findings.filter(f => f.repo === picked) : findings).filter(f => f.status === 'new' || f.status === 'triaged'));
  const failed = inRepo(cols.needsAttention);
  const watchIDs = idsOf(watches);
  const scans = inRepo(runs.filter(r => watchIDs.has(r.automationID) && r.outcome !== 'skipped'))
    .sort((a, b) => ms(b.firedAt) - ms(a.firedAt)).slice(0, 8);
  const nameOf = (id: string) => autos.find(a => a.id === id)?.name ?? '';
  return (
    <div className="bx-ah-scroll">
      <div className="bx-cr-overview">
        <div className="bx-cr-tiles">
          <StatTile value={watches.length} label="Watched repositories" icon="eye" tint="var(--accent)" detail={`${continuous} scanning continuously`} onClick={showRepositories} />
          <StatTile value={s.open} label="Open findings" icon="exclamationmark.shield" tint={(s.openBySeverity.critical ?? 0) > 0 ? 'var(--red)' : 'var(--orange)'}
                    chips={(['critical', 'high'] as const).filter(x => (s.openBySeverity[x] ?? 0) > 0).map(x => [x, s.openBySeverity[x]] as [string, number])}
                    onClick={() => showFindings({ status: 'open', severity: '' })} />
          <StatTile value={s.fixedRecently} label="Fixed in the last 30 days" icon="checkmark.shield" tint="var(--green)" onClick={() => showFindings({ status: 'fixed' })} />
          <StatTile value={cols.inProgress.length} label="Runs in progress" icon="play.circle" tint="var(--blue)"
                    detail={cols.needsAttention.length ? `${cols.needsAttention.length} need${cols.needsAttention.length === 1 ? 's' : ''} attention` : undefined} detailTint="var(--orange)" onClick={showRuns} />
        </div>
        <PipelineCard findings={findings} repos={repos} repo={picked} setRepo={setRepo} />
        <HubCard title="Needs attention" trailing={open.length > 8 && <button className="bd-link-btn" onClick={() => showFindings({ status: 'open' }, picked)}>All {open.length}</button>}>
          {!open.length && !failed.length ? <div className="bx-cr-none">Nothing needs you right now.</div> : (
            <div className="bx-cr-rows">
              {open.slice(0, 8).map(f => <FindingRow key={f.id} f={f} fa={fa} onOpen={() => showFindings({ selected: f.id, status: 'open', severity: '', search: '' }, null)} />)}
              {failed.slice(0, 5).map(r => (
                <div key={r.id} className="bx-cr-arow" onClick={() => openRun(r)}>
                  <span style={{ width: 64, flexShrink: 0 }}><SF name={outcomeGlyph(r.outcome)} size={14} color={outcomeTint(r.outcome)} /></span>
                  <span className="bd-stack" style={{ gap: 2, minWidth: 0 }}>
                    <span className="bx-cr-title truncate">{nameOf(r.automationID) || 'Deleted automation'}</span>
                    <span className="secondary" style={{ fontSize: 11 }}>{r.detail}</span>
                  </span>
                  <span className="spacer" style={{ minWidth: 8 }} />
                  <span className="bx-cr-when">{relNamed(r.firedAt)}</span>
                  {canRunAnyway(r) && <Button size="small" title={RUN_ANYWAY_HELP} onClick={e => { e.stopPropagation(); runAnyway(r); }}>Run Anyway</Button>}
                  <Button size="small" onClick={e => { e.stopPropagation(); acknowledge(r.id); }}>Dismiss</Button>
                </div>
              ))}
            </div>
          )}
        </HubCard>
        <HubCard title="Recent scans">
          {!scans.length ? <div className="bx-cr-none">No scans yet — they appear here as the watches run.</div> : (
            <div className="bx-cr-rows">
              {scans.map(r => {
                const live = isLive(r);
                const fresh = findings.filter(f => (f.runIDs ?? []).at(-1) === r.id).length;
                return (
                  <div key={r.id} className="bx-cr-arow scan" onClick={() => openRun(r)}>
                    <span style={{ width: 20, flexShrink: 0, display: 'grid', placeItems: 'center' }}>
                      {live ? <MiniSpinner /> : <SF name={r.completedAt ? 'checkmark.circle.fill' : outcomeGlyph(r.outcome)} size={15} color={r.completedAt ? 'var(--green)' : outcomeTint(r.outcome)} />}
                    </span>
                    <span className="bd-stack" style={{ gap: 2, minWidth: 0 }}>
                      <span className="bx-cr-title truncate">{nameOf(r.automationID)}</span>
                      <span className="secondary truncate" style={{ fontSize: 11 }}>{r.detail}</span>
                    </span>
                    <span className="spacer" style={{ minWidth: 8 }} />
                    {fresh > 0 && <span style={{ fontSize: 11, fontWeight: 600, color: 'var(--orange)' }}>{fresh} new</span>}
                    <span className="bx-cr-when" style={{ width: 110 }}>{relNamed(r.firedAt)}</span>
                  </div>
                );
              })}
            </div>
          )}
        </HubCard>
      </div>
    </div>
  );
}

// ── Findings ─────────────────────────────────────────────────────────────

/** Findings by severity flowing into their status: two columns of bars
 *  joined by ribbons sized by count (HubFindingsFlow). */
export function FindingsFlow({ findings }: { findings: any[] }) {
  const [ref, W] = useWidth<HTMLDivElement>();
  const H = 150;
  const id = useRef('ff' + Math.random().toString(36).slice(2)).current;
  let body: React.ReactNode = null;
  if (!findings.length) body = <text x={W / 2} y={H / 2} textAnchor="middle" dominantBaseline="middle" className="bx-cr-flow-empty">No findings yet</text>;
  else if (W > 0) {
    const sevs = SEVERITIES.filter(s => findings.some(f => f.severity === s));
    const sts = STATUSES.filter(s => findings.some(f => f.status === s));
    const sevCount: Record<string, number> = {}, stCount: Record<string, number> = {}, pair: Record<string, number> = {};
    for (const f of findings) { sevCount[f.severity] = (sevCount[f.severity] ?? 0) + 1; stCount[f.status] = (stCount[f.status] ?? 0) + 1; pair[f.severity + '|' + f.status] = (pair[f.severity + '|' + f.status] ?? 0) + 1; }
    const layout = (keys: readonly string[], counts: Record<string, number>) => {
      const gap = 6, floor = 12, n = keys.length, total = keys.reduce((a, k) => a + (counts[k] ?? 0), 0);
      const spare = Math.max(H - gap * Math.max(n - 1, 0) - floor * n, 0);
      const out: Record<string, { y: number; h: number }> = {}; let y = 0;
      for (const k of keys) { const h = floor + (total > 0 ? spare * (counts[k] ?? 0) / total : 0); out[k] = { y, h }; y += h + gap; }
      return out;
    };
    const left = layout(sevs, sevCount), right = layout(sts, stCount);
    const barW = 5, x0 = 104, x1 = W - 130, mx = (x0 + x1) / 2;
    const lc: Record<string, number> = {}, rc: Record<string, number> = {};
    for (const s of sevs) lc[s] = left[s].y; for (const s of sts) rc[s] = right[s].y;
    const ribbons: React.ReactNode[] = [], grads: React.ReactNode[] = [];
    for (const sv of sevs) for (const sx of sts) {
      const n = pair[sv + '|' + sx] ?? 0; if (!n) continue;
      const l = lc[sv], r = rc[sx];
      const hl = left[sv].h * n / sevCount[sv], hr = right[sx].h * n / stCount[sx];
      const faded = !isOpen(sx), gid = `${id}-${sv}-${sx}`, [bc, ba] = band(sx);
      grads.push(<linearGradient key={gid} id={gid} gradientUnits="userSpaceOnUse" x1={x0} x2={x1} y1={0} y2={0}>
        <stop offset="0" style={{ stopColor: sevTint(sv), stopOpacity: faded ? 0.12 : 0.28 }} />
        <stop offset="1" style={{ stopColor: bc, stopOpacity: ba * (faded ? 0.12 : 0.30) }} />
      </linearGradient>);
      ribbons.push(<path key={gid} fill={`url(#${gid})`} d={`M${x0} ${l} C${mx} ${l} ${mx} ${r} ${x1} ${r} L${x1} ${r + hr} C${mx} ${r + hr} ${mx} ${l + hl} ${x0} ${l + hl} Z`} />);
      lc[sv] = l + hl; rc[sx] = r + hr;
    }
    body = <>
      <defs>{grads}</defs>
      {ribbons}
      {sevs.map(s => <g key={s}>
        <rect x={x0 - barW} y={left[s].y} width={barW} height={left[s].h} rx={2} style={{ fill: sevTint(s) }} />
        <text x={x0 - barW - 8} y={left[s].y + left[s].h / 2} textAnchor="end" dominantBaseline="central" className="bx-cr-flow-label">{sevName(s)}<tspan className="n" dx={6}>{sevCount[s]}</tspan></text>
      </g>)}
      {sts.map(s => { const [c, a] = band(s); return <g key={s}>
        <rect x={x1} y={right[s].y} width={barW} height={right[s].h} rx={2} style={{ fill: c, fillOpacity: a }} />
        <text x={x1 + barW + 8} y={right[s].y + right[s].h / 2} dominantBaseline="central" className="bx-cr-flow-label">{statusName(s)}<tspan className="n" dx={6}>{stCount[s]}</tspan></text>
      </g>; })}
    </>;
  }
  return <div ref={ref} className="bx-cr-flow"><svg width={W} height={H} role="img" aria-label="Findings by severity and status">{body}</svg></div>;
}

function FindingDetail({ f, st, fa, others, onClose, onOpenTask, openRun }: {
  f: any; st: RemoteState; fa: FindingActions; others: any[]; onClose: () => void; onOpenTask: (id: string) => void; openRun: (r: Run) => void;
}) {
  const task = f.taskID ? tasksOf(st).find(t => t.id === f.taskID) : undefined;
  const runs = ((f.runIDs ?? []) as string[]).map(id => runsOf(st).find(r => r.id === id)).filter(Boolean) as Run[];
  const autos = automationsOf(st);
  const loc = location(f);
  const src = f.file ? `https://github.com/${f.repo}/blob/${f.commit ?? 'HEAD'}/${f.file}${f.line != null ? `#L${f.line}${f.endLine > f.line ? `-L${f.endLine}` : ''}` : ''}` : null;
  const dismiss = () => confirm({ title: 'Dismiss this finding?', message: "Later scans that see it again won't reopen it.",
    buttons: [{ label: 'Dismiss', action: () => fa.setStatus(f.id, 'dismissed', 'Dismissed') }, { label: 'Cancel', role: 'cancel' }] });
  const statusMenu = (e: React.MouseEvent) => fa.openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), [
    ...(['new', 'triaged', 'fixed'] as const).map(s => ({ label: `Mark as ${statusName(s)}`, disabled: f.status === s, action: () => fa.setStatus(f.id, s) })),
    { label: 'Dismiss…', disabled: f.status === 'dismissed', action: dismiss },
    ...(others.length ? [{ separator: true }, { header: 'Duplicate of' }, ...sortedForTriage(others).slice(0, 40).map(o => ({ label: o.title, action: () => fa.markDuplicate(f.id, o.id) }))] : []),
    { separator: true }, { label: 'Delete Finding', destructive: true, action: () => { fa.deleteFinding(f.id); onClose(); } },
  ]);
  const stageText = (t: CodingTask) => t.stage === 'backlog' ? ((t as any).lastError ?? 'Fix not started') : t.stage === 'planning' ? 'Planning'
    : t.stage === 'inProgress' ? 'Agent working on the fix' : t.stage === 'testing' ? 'Ready for review'
    : (t as any).merged ? 'Merged' : (t as any).prOpened ? 'Pull request opened' : 'Closed';
  const canFix = isOpen(f.status) && (!f.taskID || f.status === 'triaged');
  return (
    <div className="bx-cr-detail">
      <div className="bx-cr-detail-head">
        <SeverityBadge severity={f.severity} />
        <span className="secondary" style={{ fontSize: 11 }}>{categoryName(f.category)}{f.cwe ? ' · ' + f.cwe : ''}</span>
        <span className="spacer" />
        <button className="bx-cr-more bx-cr-close" onClick={onClose} title="Close"><SF name="xmark" size={18} weight={300} /></button>
      </div>
      <div className="bx-cr-detail-body selectable">
        <div style={{ fontSize: 15, fontWeight: 600 }}>{f.title}</div>
        <div className="bd-hrow" style={{ gap: 8 }}>
          <button className="btn small bx-cr-statusbtn" onClick={statusMenu} title="Change the status">
            {/* A pull-down's title is its text: NSMenu drops the label's dot. */}
            <span className="bx-cr-statusbtn-label">{statusName(f.status)}</span><ChevronDownGlyph size={6} weight={1.4} />
          </button>
          <span className="spacer" />
          {f.status === 'new' && <Button size="small" onClick={() => fa.setStatus(f.id, 'triaged')}>Move to Backlog</Button>}
          {isOpen(f.status) ? <Button size="small" onClick={dismiss}>Dismiss…</Button> : <Button size="small" onClick={() => fa.setStatus(f.id, 'new')}>Reopen</Button>}
        </div>
        {f.statusNote && <div className="secondary" style={{ fontSize: 11 }}>{f.statusNote}</div>}
        {f.screenWarning && <div className="bd-hrow" style={{ gap: 5, fontSize: 11, color: 'var(--orange)' }}><SF name="exclamationmark.shield.fill" size={12} />Flagged by the prompt-injection screen: {f.screenWarning}</div>}
        {task && task.stage === 'backlog' && (task as any).lastError ? (
          <div className="bx-cr-fixbox error">
            <div className="bd-hrow" style={{ gap: 5, alignItems: 'flex-start', color: 'var(--red)', fontSize: 11.5 }}><SF name="exclamationmark.triangle.fill" size={12} />The fix couldn't start: {(task as any).lastError}</div>
            <div className="bd-hrow" style={{ gap: 8 }}>
              <Button size="large" variant="prominent" icon="arrow.clockwise" style={{ flex: 1 }} onClick={() => fa.fix(f.id)}>Retry the Fix</Button>
              <Button size="large" onClick={() => onOpenTask(task.id)}>Open Task</Button>
            </div>
          </div>
        ) : task ? (
          <div className="bx-cr-fixbox">
            <SF name="wrench.and.screwdriver" size={13} color="var(--blue)" />
            <span className="bd-stack" style={{ gap: 1, flex: 1, minWidth: 0 }}>
              <span className="truncate" style={{ fontSize: 12, fontWeight: 500 }}>{task.title}</span>
              <span className="secondary" style={{ fontSize: 11 }}>{stageText(task)}</span>
            </span>
            <Button size="small" onClick={() => onOpenTask(task.id)}>Open</Button>
          </div>
        ) : canFix ? (
          <div className="bd-stack" style={{ gap: 6 }}>
            <Button size="large" variant="prominent" className="bx-cr-wide bx-cr-startfix" onClick={() => fa.fix(f.id)}><WrenchScrewdriverGlyph size={16} />Start a Fix</Button>
            {/* Menu(.button).controlSize(.large): sized to its label, the indicator after it. */}
            <button className="btn large bx-cr-askbtn" onClick={e => fa.openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), fa.routeItems(f))}>
              <SF name="person.2.wave.2" size={18} />Ask a Session or the Switchboard…<ChevronDownGlyph size={9.5} weight={1.6} />
            </button>
            <div className="secondary" style={{ fontSize: 11 }}>An agent fixes it on a branch of its own — or the Switchboard proposes which of your running sessions should. You review the change before anything merges.</div>
          </div>
        ) : null}
        <div className="bx-cr-meta">
          <span>Repository</span><a href={`https://github.com/${f.repo}`} target="_blank" rel="noreferrer">{f.repo}</a>
          {loc && <><span>Location</span>{src ? <a className="mono" href={src} target="_blank" rel="noreferrer">{loc}</a> : <span className="mono">{loc}</span>}</>}
          {f.commit && <><span>Commit</span><span className="mono">{String(f.commit).slice(0, 10)}</span></>}
          <span>First seen</span><span>{dateTime(f.firstSeenAt)}</span>
          <span>Last seen</span><span>{dateTime(f.lastSeenAt)}{f.seenCount > 1 ? ` · reported ${f.seenCount} times` : ''}</span>
        </div>
        <div className="bx-cr-section"><div className="bx-cr-section-title">What's wrong</div><Markdown inlineOnly text={f.summary ?? ''} /></div>
        {f.evidence && <div className="bx-cr-section"><div className="bx-cr-section-title">Evidence</div><pre className="bx-cr-evidence">{f.evidence}</pre></div>}
        {f.recommendation && <div className="bx-cr-section"><div className="bx-cr-section-title">Recommendation</div><Markdown inlineOnly text={f.recommendation} /></div>}
        {runs.length > 0 && (
          <div className="bx-cr-section"><div className="bx-cr-section-title">Reported by</div>
            {runs.map(r => <button key={r.id} className="bx-cr-runlink" onClick={() => openRun(r)}><span className="truncate">{autos.find(a => a.id === r.automationID)?.name ?? ''}</span><span className="spacer" /><span className="secondary">{dateTime(r.firedAt)}</span></button>)}
          </div>
        )}
      </div>
    </div>
  );
}

/** The findings table's rows: status, severity, repository and search
 *  filters, most severe first. */
export function filterFindings(all: any[], q: Pick<FindingsQuery, 'status' | 'severity' | 'search'>, repo: string | null): any[] {
  const needle = q.search.trim().toLowerCase();
  return sortedForTriage(all.filter(f =>
    (q.status === 'all' || (q.status === 'open' ? isOpen(f.status) : f.status === q.status))
    && (!q.severity || f.severity === q.severity) && (!repo || f.repo === repo)
    && (!needle || [f.title, f.file ?? '', f.summary ?? '', f.cwe ?? '', f.repo].join(' ').toLowerCase().includes(needle))));
}

export function CodeReviewFindings({ st, fa, q, setQ, repoFilter, setRepoFilter, onOpenTask, openRun, checked, setChecked }: {
  st: RemoteState; fa: FindingActions; q: FindingsQuery; setQ: (p: Partial<FindingsQuery>) => void;
  repoFilter: string | null; setRepoFilter: (r: string | null) => void; onOpenTask: (id: string) => void; openRun: (r: Run) => void;
  /** Ticked findings, for the bulk bar (the hub keeps them across tabs). */
  checked: Set<string>; setChecked: (s: Set<string>) => void;
}) {
  const all = (st.automations?.findings ?? []) as any[];
  const watched = ((st.automations?.watches ?? []) as any[]).map(w => w.repo);
  const repos = [...new Set(all.map(x => x.repo as string))].sort();
  const repo = repoFilter && (watched.includes(repoFilter) || repos.includes(repoFilter)) ? repoFilter : null;
  const rows = filterFindings(all, q, repo);
  const ids = rows.map(r => r.id as string);
  // Only a finding the filters show can be on the detail panel: one they
  // exclude (another repository picked since, a status filter it no longer
  // matches) must not stay there with live Fix / status / delete controls
  // beside a table that says something else is in scope.
  const sel = q.selected ? rows.find(x => x.id === q.selected) : undefined;
  const compact = !!sel;
  const listRef = useRef<HTMLDivElement>(null);
  const anchor = useRef<string | null>(null);
  // The rows changed (a filter, a status moving out of the one shown): a
  // selected finding that left them is deselected, and ticks stay only on
  // rows still shown — a bulk action never reaches a finding out of sight.
  const prevIDs = useRef<string[]>(ids);
  const idsKey = ids.join(',');
  useEffect(() => {
    const kept = selectionAfterChange(q.selected, prevIDs.current, ids);
    if (kept !== q.selected) setQ({ selected: kept });
    const shown = ticksShown(checked, ids);
    if (shown.size !== checked.size) setChecked(shown);
    prevIDs.current = ids;
  }, [idsKey]); // eslint-disable-line react-hooks/exhaustive-deps
  // Esc clears the ticks.
  useEffect(() => {
    if (!checked.size) return;
    const on = (e: KeyboardEvent) => { if (e.key === 'Escape' && !document.querySelector('.sheet-backdrop, .menu')) setChecked(new Set()); };
    window.addEventListener('keydown', on);
    return () => window.removeEventListener('keydown', on);
  }, [checked, setChecked]);
  const toggle = (id: string) => { const n = new Set(checked); n.has(id) ? n.delete(id) : n.add(id); setChecked(n); anchor.current = id; };
  const click = (e: React.MouseEvent, id: string) => {
    if (e.shiftKey || isMod(e as any)) {
      if (e.shiftKey && anchor.current) setChecked(new Set([...checked, ...range(anchor.current, id, ids)]));
      else { const n = new Set(checked); n.has(id) ? n.delete(id) : n.add(id); setChecked(n); }
      anchor.current = id;
    } else {
      setQ({ selected: q.selected === id ? null : id });
      anchor.current = id;
    }
  };
  const move = (d: number) => {
    if (!rows.length) return;
    const i = rows.findIndex(r => r.id === q.selected);
    const next = rows[i < 0 ? 0 : Math.min(Math.max(i + d, 0), rows.length - 1)];
    setQ({ selected: next.id });
    listRef.current?.querySelector(`[data-id="${next.id}"]`)?.scrollIntoView({ block: 'nearest' });
  };
  const allState = tickAllState(checked, ids);
  const tickedRows = rows.filter(r => checked.has(r.id));
  const rootRef = useRef<HTMLDivElement>(null);
  useMonoTrack(rootRef, '--bx-mono-track');
  return (
    <div className="bx-cr-findings" ref={rootRef}>
      <FindingsFlow findings={repo ? all.filter(f => f.repo === repo) : all} />
      <div className="bx-cr-filters">
        <SearchField value={q.search} onChange={v => setQ({ search: v })} placeholder="Search findings" style={{ flex: 1 }} />
        <span className="bx-cr-flabel">Status</span>
        <FilterPopUp value={q.status} onChange={v => setQ({ status: v })} options={[{ value: 'open', label: 'Open' }, { value: 'all', label: 'All' }, { value: '-', label: '', divider: true }, ...STATUSES.map(s => ({ value: s as string, label: statusName(s) }))]} />
        <span className="bx-cr-flabel">Severity</span>
        <FilterPopUp value={q.severity} onChange={v => setQ({ severity: v })} options={[{ value: '', label: 'Any severity' }, ...SEVERITIES.map(s => ({ value: s as string, label: sevName(s) }))]} />
        {repos.length > 1 && <><span className="bx-cr-flabel">Repository</span>
          <FilterPopUp value={repo ?? ''} onChange={v => setRepoFilter(v || null)} options={[{ value: '', label: 'All repositories' }, ...repos.map(r => ({ value: r, label: r }))]} /></>}
        <span className="bx-cr-count">{rows.length} finding(s)</span>
      </div>
      <div className="bx-cr-split-pane">
        <div className="bx-cr-table" tabIndex={0} onKeyDown={e => { if (e.key === 'ArrowDown') { e.preventDefault(); move(1); } else if (e.key === 'ArrowUp') { e.preventDefault(); move(-1); } }}>
          {!all.length ? (
            <div className="empty-state" style={{ flex: 1 }}><SF name="checkmark.shield" size={30} color="var(--label-tertiary)" /><h3>No findings yet</h3>
              <span>Findings appear here as the repository watches scan. Watch a repository from the Repositories tab.</span></div>
          ) : !rows.length ? (
            <div className="empty-state" style={{ flex: 1 }}><SF name="line.3.horizontal.decrease.circle" size={30} color="var(--label-tertiary)" /><h3>No matching findings</h3>
              <span>Nothing matches these filters.</span>
              <Button onClick={() => { setQ({ search: '', severity: '', status: 'all' }); setRepoFilter(null); }}>Clear Filters</Button></div>
          ) : <>
            <div className="bx-cr-thead">
              <button className="bx-cr-tick" title={allState === 'all' ? 'Untick All' : 'Tick All Shown'} aria-label={allState === 'all' ? 'Untick All' : 'Tick All Shown'}
                      style={{ color: allState === 'none' ? 'var(--label-secondary)' : 'var(--accent)' }}
                      onClick={() => setChecked(allState === 'all' ? new Set() : new Set(ids))}>
                <TickGlyph state={allState === 'all' ? 'on' : allState === 'some' ? 'some' : 'off'} />
              </button>
              <span style={{ width: 72 }}>Severity</span><span style={{ flex: 1 }}>Finding</span>
              {!compact && <span style={{ width: 160 }}>Repository</span>}
              <span style={{ width: 104 }}>Status</span>
              {!compact && <span style={{ width: 120 }}>Seen</span>}
              <span style={{ width: 78 + 20 + 12 }} />
            </div>
            <div className="bx-cr-tbody" ref={listRef} style={{ paddingBottom: checked.size ? 72 : 6 }}>
              {rows.map(f => {
                const ticked = checked.has(f.id);
                return (
                  <div key={f.id} data-id={f.id} className={cx('bx-cr-trow', q.selected === f.id && 'on', ticked && 'ticked')}
                       style={{ ['--sev' as any]: sevTint(f.severity), ['--sev-a' as any]: isOpen(f.status) ? '90%' : '35%' }}
                       onClick={e => click(e, f.id)}
                       onContextMenu={e => fa.rowMenu(e, f, () => setQ({ selected: f.id }))}>
                    <button className={cx('bx-cr-tick', 'row', ticked && 'on')} onClick={e => { e.stopPropagation(); toggle(f.id); }}
                            title="Tick to act on several findings at once (⌘-click, ⇧-click a range)" aria-label={ticked ? 'Untick' : 'Tick'}>
                      <TickGlyph state={ticked ? 'on' : 'off'} />
                    </button>
                    <span style={{ width: 72, flexShrink: 0 }}><SeverityBadge severity={f.severity} compact /></span>
                    <span className="bd-stack" style={{ gap: 2, flex: 1, minWidth: 0 }}>
                      <span className="bd-hrow" style={{ gap: 5, minWidth: 0 }}>
                        {f.screenWarning && <span title="Flagged by the prompt-injection screen"><SF name="exclamationmark.shield.fill" size={12} color="var(--orange)" /></span>}
                        <span className="bx-cr-title truncate">{f.title}</span>
                      </span>
                      <span className="bx-cr-loc truncate">{compact ? [f.repo, location(f)].filter(Boolean).join(' · ') : (location(f) || categoryName(f.category))}</span>
                    </span>
                    {!compact && <span className="secondary truncate" style={{ width: 160, flexShrink: 0, fontSize: 12 }}>{f.repo}</span>}
                    <span style={{ width: 104, flexShrink: 0 }}><StatusPill status={f.status} /></span>
                    {!compact && <span className="secondary truncate" style={{ width: 120, flexShrink: 0, fontSize: 11.5 }}>{relNamed(f.lastSeenAt)}{f.seenCount > 1 ? ` · ×${f.seenCount}` : ''}</span>}
                    <FixButton f={f} fa={fa} />
                    <RowMenuButton f={f} fa={fa} />
                  </div>
                );
              })}
            </div>
          </>}
          {tickedRows.length > 0 && <FindingsBulkBar findings={tickedRows} st={st} fa={fa} clear={() => setChecked(new Set())} />}
        </div>
        {sel && <FindingDetail f={sel} st={st} fa={fa} onClose={() => setQ({ selected: null })} onOpenTask={onOpenTask} openRun={openRun}
                               others={all.filter(o => o.repo === sel.repo && o.profileID === sel.profileID && o.id !== sel.id && o.status !== 'duplicate')} />}
      </div>
    </div>
  );
}

/** The filter bar's pop-ups: as wide as their widest item, as a
 *  `.fixedSize()` NSPopUpButton is (hidden copies of every label size it). */
function FilterPopUp({ value, onChange, options }: { value: string; onChange: (v: string) => void; options: { value: string; label: string; divider?: boolean }[] }) {
  return (
    <span className="bx-cr-pop">
      <PopUp value={value} onChange={onChange} options={options} />
      {options.filter(o => !o.divider).map(o => <span key={o.value} className="bx-cr-pop-ghost" aria-hidden>{o.label}</span>)}
    </span>
  );
}

/** `circle` / `checkmark.circle.fill` / `minus.circle.fill` at 14 pt, filled as the SF Symbols are. */
function TickGlyph({ state }: { state: 'off' | 'on' | 'some' }) {
  if (state === 'off') return <RingGlyph />;
  return <span className="bx-cr-disc"><SF name={state === 'on' ? 'checkmark' : 'minus'} size={9} weight={700} /></span>;
}

/** The bar over the Findings table while findings are ticked: send them all
 *  to one session (or a Switchboard), start their fixes, triage them
 *  (FindingsBulkBar). One flash per batch. */
function FindingsBulkBar({ findings, st, fa, clear }: { findings: any[]; st: RemoteState; fa: FindingActions; clear: () => void }) {
  const can = handable(findings);
  const t = triage(findings);
  const sessions = sessionChoices(st);
  const rooms = (st.agentRooms ?? []) as { id: string; name: string }[];
  const many = (send: (id: string, ok: boolean) => Promise<HandOverReply>, ids: string[], confirmed: Set<string>, success: (n: number) => string) => {
    const tally = new Tally(ids.length);
    for (const id of ids) send(id, confirmed.has(id)).then(r => {
      tally.add(r);
      if (!tally.finished) return;
      if (tally.firstFailure) fa.showFlash(partialText(tally.sent, tally.total, tally.firstFailure), true);
      else fa.showFlash(success(tally.sent));
    });
  };
  /** Runs `go` on the findings an agent can take — asking first when some
   *  were flagged (sent confirmed, or left out) — then clears the ticks. */
  const gated = (go: (confirmed: Set<string>, ids: string[]) => void) => {
    const ids = can.map(f => f.id as string);
    const flagged = new Set(can.filter(f => f.screenWarning).map(f => f.id as string));
    const run = (include: boolean) => {
      const g = gate(ids, flagged, include);
      if (!g.send.length) fa.showFlash('Nothing was sent: every one of them was flagged.', true);
      else go(g.confirmed, g.send);
      clear();
    };
    if (!flagged.size) { run(false); return; }
    confirm({
      title: `${flagged.size} of these findings were flagged`,
      message: 'The prompt-injection screen flagged their text. It came from an agent reading repository content, and the agent you hand them to would read it too.',
      buttons: [{ label: 'Hand Them Over Anyway', role: 'destructive', action: () => run(true) },
                { label: 'Skip the Flagged Ones', action: () => run(false) }, { label: 'Cancel', role: 'cancel' }],
    });
  };
  const routeAll = (room?: string) => gated((ok, ids) => many((id, c) => fa.quiet.route(id, room, c), ids, ok,
    n => `Asked the Switchboard about ${n} findings — it will propose sessions and wait for your OK.`));
  const sendMenu = (e: React.MouseEvent) => {
    const items: MenuItem[] = [];
    if (sessions.length) {
      items.push({ header: 'Sessions' });
      for (const c of sessions) items.push({ label: c.label, action: () => gated((ok, ids) => many((id, k) => fa.quiet.ask(id, c.id, k), ids, ok, n => `Sent ${n} findings to ${c.short}.`)) });
      items.push({ separator: true });
    }
    items.push({ header: 'Switchboard' }, { label: 'Ask the Switchboard Who Should Fix Them', action: () => routeAll() });
    for (const r of rooms) items.push({ label: `Ask ${r.name}'s Switchboard`, action: () => routeAll(r.id) });
    fa.openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), items);
  };
  const triageMenu = (e: React.MouseEvent) => {
    const apply = (ids: string[], status: string, note?: string) => { ids.forEach(id => fa.setStatus(id, status, note)); clear(); };
    const items: MenuItem[] = [];
    if (t.backlog.length) items.push({ label: 'Move to Backlog', action: () => apply(t.backlog, 'triaged') });
    if (t.close.length) items.push({ label: 'Mark as Fixed', action: () => apply(t.close, 'fixed', 'Marked fixed by hand') },
                                   { label: 'Dismiss (Not an Issue)', action: () => apply(t.close, 'dismissed', 'Dismissed') });
    if (t.reopen.length) items.push({ label: 'Reopen', action: () => apply(t.reopen, 'new') });
    fa.openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), items);
  };
  return (
    <div className="bx-cr-bulk-wrap">
      <div className="bx-cr-bulk">
        <span className="bx-cr-bulk-n">{findings.length} selected</span>
        <span className="bx-cr-bulk-div" />
        {/* Measured against the Mac's .controlSize(.small) buttons: a 20 pt
            rounded rect, the title 26 pt in, a menu's chevron 16.5 pt past it. */}
        <button className="bx-cr-bbtn prominent pull" disabled={!can.length} onClick={sendMenu}
                title={can.length < findings.length ? 'Only open findings without a fix yet go to an agent' : 'Hand them all to one session, or a Switchboard'}>
          <span className="bx-cr-bico"><PaperplaneFillGlyph /></span>Send {can.length} To…<ChevronDownGlyph size={7} weight={1.5} />
        </button>
        <button className="bx-cr-bbtn bordered" disabled={!can.length} title="A new fix session for each"
                onClick={() => gated((ok, ids) => many(fa.quiet.fix, ids, ok, n => `Started ${n} fixes.`))}>
          <WrenchScrewdriverGlyph size={13} />Start Fixes
        </button>
        <button className="bx-cr-bbtn pull triage" onClick={triageMenu}>
          <span className="bx-cr-bico"><SF name="tray.full" size={15} /></span>Triage<ChevronDownGlyph size={7} weight={1.5} />
        </button>
        <button className="bx-cr-bulk-close" title="Clear the Selection (Esc)" aria-label="Clear the Selection (Esc)" onClick={clear}>
          <span className="bx-cr-disc sm"><SF name="xmark" size={7} weight={700} /></span>
        </button>
      </div>
    </div>
  );
}
