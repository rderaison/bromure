// The decisions inbox: the views — a port of DecisionInboxView.swift.
//
// One calm column of mail. The list ranks what needs the user; a message
// opens as a letter (who asks, what they said, what they need) with its
// answer one key away. The chat it came from never shows unless asked for.

import React, { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react';
import { SF } from '../../ui/icons';
import { AgentAvatar } from '../sidebar/AgentAvatar';
import '../stage/chat/chat.css';
import { Markdown, renderInline } from '../stage/chat/Markdown';
import { DisplayCard } from '../stage/chat/ItemViews';
import { useMonoTrack } from '../../ui/monoTrack';
import { toolDisplayName } from '../stage/sessionState';
import { modKey } from '../../platform';
import type { TranscriptItem, TranscriptQuestion } from '../stage/transcript/types';
import { cardHighlight, cardOptions, failureHeadline, isBlanketApproval, promptHeadline, type TerminalPrompt } from './screen';
import {
  DecisionInboxModel, KIND_LABEL, KIND_SYMBOL, PRIORITY_LABEL, TAB_TITLE, isAsk, sender as senderOf,
  type Decision, type DecisionKind, type InboxSnapshot, type Priority, type Tab,
} from './model';
import { keyOwnedByControl, composing } from '../../ui/keys';
import { rowID, rowIsAsk } from './groups';
import { DecisionGroupBar, DecisionGroupRow, DecisionMemberRow, GroupingButton, InboxBatchNote } from './InboxGroupViews';
import './inbox.css';

/** Profile.Tool.allCases: the filter chips' order. */
export const TOOL_ORDER = ['claude', 'codex', 'grok', 'kimi', 'omp', 'hermes', 'muse'];
const TABS: Tab[] = ['needsYou', 'inProgress', 'done'];

const RED = '#E5484D', ORANGE = '#F76B15';
export function kindTint(k: DecisionKind): string {
  switch (k) {
    case 'question': case 'taskAsk': return 'var(--accent)';
    case 'approval': return ORANGE;
    case 'signIn': return '#8E4EC6';
    case 'failure': case 'consent': return RED;
    case 'turnDone': return '#30A46C';
  }
}
function priorityTint(p: Priority): string {
  return p === 4 ? RED : p === 3 ? ORANGE : p === 2 ? 'var(--label-secondary)' : 'var(--ib-secondary-60)';
}

const sameDay = (a: Date, b: Date) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
/** InboxStyle.relative. */
export function relative(at: number, now = Date.now()): string {
  const s = Math.max(0, (now - at) / 1000);
  if (s < 60) return 'now';
  if (s < 3600) return `${Math.floor(s / 60)} min`;
  const d = new Date(at);
  if (sameDay(d, new Date(now))) return d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  if (s < 6 * 86400) return d.toLocaleDateString(undefined, { weekday: 'short' });
  return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}
/** `.formatted(date: .abbreviated, time: .shortened)`: "Dec 18, 2026 at 9:49 PM". */
export function letterDate(at: number): string {
  const d = new Date(at);
  return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' }) + ' at '
    + d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
}

export const senderName = (d: Decision) => senderOf(d, toolDisplayName);

export function useInbox(model: DecisionInboxModel): InboxSnapshot {
  return useSyncExternalStore(model.subscribe, model.getSnapshot);
}

// ── shared bits ──

/** Signal-strength bars: how pressing it is, at a glance. */
export function PriorityBars({ priority }: { priority: Priority }) {
  const lit = priority >= 3 ? 3 : priority === 2 ? 2 : 1;
  return (
    <span className="ib-bars" aria-label={PRIORITY_LABEL[priority]}>
      {[1, 2, 3].map(i => <span key={i} style={{ height: 3 + i * 3, background: i <= lit ? priorityTint(priority) : undefined }} />)}
    </span>
  );
}

/** The two kind symbols Lucide has no likeness of, drawn on its 24-unit grid
 *  so they take the same size and stroke as the Lucide glyphs beside them:
 *  lock.shield (a shield with a lock inside, not a tick) and
 *  questionmark.bubble (a square bubble, not a round one). */
const KIND_GLYPH: Record<string, React.ReactNode> = {
  'lock.shield': <>
    <path d="M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z" />
    <rect x="9" y="11" width="6" height="5" rx="1" fill="currentColor" stroke="none" />
    <path d="M10.3 11V9.7a1.7 1.7 0 0 1 3.4 0V11" />
  </>,
  'questionmark.bubble': <>
    <path d="M22 17a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 21.286V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2z" />
    <path d="M9.6 8.4a2.5 2.5 0 1 1 3.4 2.3c-.6.3-1 .8-1 1.5v.3" />
    <circle cx="12" cy="15.4" r=".4" fill="currentColor" />
  </>,
};

/** A kind's symbol: the drawn likeness when Lucide has none, else the Lucide one. */
function KindSymbol({ name, size, weight, color, style }: { name: string; size: number; weight: number; color?: string; style?: React.CSSProperties }) {
  const g = KIND_GLYPH[name];
  if (!g) return <SF name={name} size={size} weight={weight} color={color} style={style} />;
  const stroke = weight >= 700 ? 2.6 : weight >= 600 ? 2.2 : weight >= 500 ? 1.9 : 1.6;
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color ?? 'currentColor'} strokeWidth={stroke}
         strokeLinecap="round" strokeLinejoin="round" style={{ flexShrink: 0, color, ...style }} aria-hidden>{g}</svg>
  );
}

let maskSeq = 0;
/** lock.shield.fill as the Mac draws it in the mark (measured at 28 pt): a
 *  white shield with the lock punched through, so the tile's gradient shows
 *  in the lock. Coordinates are in the mark's own box. */
function LockShield({ size }: { size: number }) {
  const [id] = useState(() => 'ib-ls' + maskSeq++);
  return (
    <svg width={size} height={size} viewBox="0 0 28 28" aria-hidden style={{ position: 'absolute', inset: 0 }}>
      <mask id={id}>
        <path d="M13.6 7.6c1.7.8 3.5 1.3 4.8 1.5.4.1.6.4.6.8v4.2c0 3.4-2.1 5.6-5.4 6.8-3.3-1.2-5.4-3.4-5.4-6.8V9.9c0-.4.2-.7.6-.8 1.3-.2 3.1-.7 4.8-1.5Z" fill="#fff" />
        <rect x="11.2" y="13.4" width="4.8" height="4.4" rx="0.7" fill="#000" />
        <path d="M12.45 13.5v-1.8a1.15 1.15 0 0 1 2.3 0v1.8" fill="none" stroke="#000" strokeWidth="1.1" />
      </mask>
      <rect width="28" height="28" fill="#fff" mask={`url(#${id})`} />
    </svg>
  );
}

/** Who's asking: the agent's mark, or Bromure's shield. */
function SenderMark({ tool, kind, size = 26 }: { tool?: string; kind?: DecisionKind; size?: number }) {
  if (tool) return <AgentAvatar tool={tool} size={size} />;
  const task = kind === 'taskAsk';
  return (
    <span className="ib-mark" style={{
      width: size, height: size, borderRadius: size * 0.27,
      background: task ? 'linear-gradient(135deg, #3E63DD, #6E56CF)' : 'linear-gradient(135deg, #E5484D, #C2298A)',
    }}>
      {task ? <SF name="checklist" size={size * 0.46} weight={600} color="#fff" /> : (
        <LockShield size={size} />
      )}
    </span>
  );
}

function Chip({ text, symbol, tint, leading }: { text: string; symbol?: string; tint?: string; leading?: React.ReactNode }) {
  return (
    <span className="ib-chip">
      {leading}
      {symbol && // SF's 10.5 pt glyph inks about a quarter bigger than Lucide's 10.5 box, with a
        // right bearing: drawn at 12.5 with 1.5 pt after, the label lands where the Mac's does.
        <KindSymbol name={symbol} size={12.5} weight={600} color={tint ?? 'var(--label-secondary)'} style={{ marginRight: 1.5 }} />}
      {text && <span>{text}</span>}
    </span>
  );
}

/** A key's label, drawn like the key. */
export function Keycap({ k, inverted }: { k: string; inverted?: boolean }) {
  return <span className={'ib-keycap' + (inverted ? ' inv' : '')}>{k}</span>;
}

/** The big rounded button of the action bar. */
export function PillButton({ title, k, primary = true, tint, busy, disabled, onClick }: {
  title: string; k?: string; primary?: boolean; tint?: string; busy?: boolean; disabled?: boolean; onClick: () => void;
}) {
  return (
    <button type="button" className={'ib-pill' + (primary ? ' primary' : '')} disabled={disabled || busy}
            style={primary && tint ? ({ '--ib-tint': tint } as React.CSSProperties) : undefined}
            onClick={onClick}>
      {busy && <span className="ib-spin" />}
      <span className="ib-pill-title">{title}</span>
      {k && <Keycap k={k} inverted={primary} />}
    </button>
  );
}

/** Seconds left on a question Bromure asks with a deadline. */
function Countdown({ deadline, className }: { deadline: number; className?: string }) {
  const [now, setNow] = useState(Date.now());
  useEffect(() => { const t = setInterval(() => setNow(Date.now()), 1000); return () => clearInterval(t); }, []);
  const left = Math.max(0, Math.floor((deadline - now) / 1000));
  const text = left >= 60 ? `${Math.floor(left / 60)}:${String(left % 60).padStart(2, '0')}` : `${left}s`;
  return (
    <span className={'ib-countdown ' + (className ?? '')} style={{ color: left < 15 ? RED : 'var(--label-secondary)' }}>
      <SF name="timer" size={11.5} weight={500} /> {text}
    </span>
  );
}

// ── the page ──

export function DecisionInboxView({ model }: { model: DecisionInboxModel }) {
  const snap = useInbox(model);
  const d = snap.openID ? model.decision(snap.openID) : undefined;
  const root = useRef<HTMLDivElement>(null);
  useMonoTrack(root, '--ib-mono-track');
  return (
    <div className="ib" ref={root}>
      {d ? <DecisionReader key={d.id} model={model} snap={snap} decision={d} /> : <DecisionList model={model} snap={snap} />}
    </div>
  );
}

// ── the list ──

function DecisionList({ model, snap }: { model: DecisionInboxModel; snap: InboxSnapshot }) {
  const ref = useRef<HTMLDivElement>(null);
  const [menu, setMenu] = useState<{ d: Decision; x: number; y: number } | null>(null);
  useEffect(() => { ref.current?.focus({ preventScroll: true }); }, []);
  useEffect(() => {
    if (!snap.focusID) return;
    ref.current?.querySelector(`[data-id="${CSS.escape(snap.focusID)}"]`)?.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
  }, [snap.focusID]);
  const rows = model.rows;
  const firstFresh = snap.tab === 'needsYou' ? rows.find(r => !rowIsAsk(r)) : undefined;
  const onKey = (e: React.KeyboardEvent) => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    // Writing a reply to a group: every key is text there.
    if (snap.groupReply) return;
    if (keyOwnedByControl(e, e.currentTarget)) return;   // a focused button takes its own Enter/Space/Tab
    const k = e.key, f = snap.focusID;
    if (k === 'ArrowUp' || k === 'k') model.step(-1);
    else if (k === 'ArrowDown' || k === 'j') model.step(1);
    else if ((k === 'Enter' || k === 'ArrowRight') && f) {
      if (!model.group(f)) model.open(f);
      else if (k === 'Enter' || !snap.expanded.has(f)) model.toggleGroup(f);
    } else if (k === 'ArrowLeft') {
      const g = rows.find(r => r.t === 'group' && snap.expanded.has(r.g.id) && (r.g.id === f || r.g.members.some(d => d.id === f)));
      if (!g) return;
      model.toggleGroup(rowID(g));
    } else if (k === 'z') {
      if (snap.batch?.sending !== false) return;
      model.undoBatch();
    } else if (k === 'x') {
      if (!f || !model.decision(f)) return;
      model.toggleSkipped(f);
    } else if (k === 'e') {
      if (snap.tab === 'needsYou' && f) {
        const g = model.group(f);
        if (g) model.answerGroup(g, { t: 'done' }); else model.dismiss(f);
      }
    } else if (k === 'Tab' && !e.shiftKey) model.setTab(TABS[(TABS.indexOf(snap.tab) + 1) % TABS.length]);
    else return;
    e.preventDefault();
  };
  const menuFor = (d: Decision) => (e: React.MouseEvent) => { e.preventDefault(); setMenu({ d, x: e.clientX, y: e.clientY }); };
  return (
    <div className="ib-list" ref={ref} tabIndex={0} onKeyDown={onKey}>
      <ListHeader model={model} snap={snap} />
      <TabBar model={model} snap={snap} />
      <div className="ib-rule" />
      {rows.length === 0 ? <InboxEmpty model={model} snap={snap} /> : (
        <div className="ib-scroll">
          <div className="ib-rows">
            {rows.map(r => (
              <React.Fragment key={rowID(r)}>
                {r === firstFresh && <JustFinishedHeader afterAsks={rowIsAsk(rows[0])} />}
                {r.t === 'one'
                  ? <DecisionRow decision={r.d} focused={snap.focusID === r.d.id} sending={snap.sending.has(r.d.id)}
                                 error={snap.errors[r.d.id]} onOpen={() => model.open(r.d.id)} onMenu={menuFor(r.d)} />
                  : (
                    <div className="ib-group">
                      <DecisionGroupRow group={r.g} open={snap.expanded.has(r.g.id)} focused={snap.focusID === r.g.id}
                                        onToggle={() => model.toggleGroup(r.g.id)} />
                      {snap.expanded.has(r.g.id) && <>
                        {r.g.members.map(d => (
                          <DecisionMemberRow key={d.id} decision={d} kind={r.g.kind} detail={snap.details[d.id]} error={snap.errors[d.id]}
                                             last={d.id === r.g.members[r.g.members.length - 1].id} focused={snap.focusID === d.id}
                                             chosen={!snap.skipped.has(d.id)} onChoose={() => model.toggleSkipped(d.id)}
                                             onOpen={() => model.open(d.id)} onMenu={menuFor(d)} />
                        ))}
                        <DecisionGroupBar model={model} snap={snap} group={r.g} />
                      </>}
                    </div>
                  )}
              </React.Fragment>
            ))}
          </div>
        </div>
      )}
      <InboxBatchNote model={model} snap={snap} />
      {menu && (
        <RowMenu x={menu.x} y={menu.y} onClose={() => setMenu(null)} items={[
          { title: 'Open', run: () => model.open(menu.d.id) },
          ...(menu.d.sessionID ? [{ title: 'Open Session', run: () => model.host?.openChat(menu.d.sessionID!) }] : []),
          ...(snap.tab === 'needsYou' && menu.d.kind !== 'consent'
            ? [{ divider: true, title: '' }, { title: 'Mark as Done', run: () => model.dismiss(menu.d.id) }] : []),
        ]} />
      )}
    </div>
  );
}

function RowMenu({ x, y, items, onClose }: { x: number; y: number; items: { title: string; run?: () => void; divider?: boolean }[]; onClose: () => void }) {
  useEffect(() => {
    const off = () => onClose();
    window.addEventListener('mousedown', off); window.addEventListener('blur', off);
    return () => { window.removeEventListener('mousedown', off); window.removeEventListener('blur', off); };
  }, [onClose]);
  return (
    <div className="ib-menu" style={{ left: x, top: y }} onMouseDown={e => e.stopPropagation()}>
      {items.map((it, i) => it.divider ? <div key={i} className="ib-menu-div" /> : (
        <div key={i} className="ib-menu-item" onClick={() => { onClose(); it.run?.(); }}>{it.title}</div>
      ))}
    </div>
  );
}

function ListHeader({ model, snap }: { model: DecisionInboxModel; snap: InboxSnapshot }) {
  const counts = model.toolCounts(TOOL_ORDER);
  const chip = (tool: string | undefined, title: string | undefined, count: number | undefined) => (
    <button type="button" key={tool ?? 'all'} className={'ib-filter' + (snap.toolFilter === tool ? ' on' : '')}
            title={tool ? toolDisplayName(tool) : 'Every agent'} onClick={() => model.setToolFilter(tool)}>
      {tool && <AgentAvatar tool={tool} size={15} />}
      {title && <span>{title}</span>}
      {count != null && <span className="ib-num">{count}</span>}
    </button>
  );
  return (
    <div className="ib-head">
      <h1 className="ib-title">Inbox</h1>
      {(counts.length > 1 || snap.tab === 'needsYou') && (
        <div className="ib-filters">
          {counts.length > 1 && <>{chip(undefined, 'All', undefined)}{counts.map(c => chip(c.tool, undefined, c.count))}</>}
          {snap.tab === 'needsYou' && <GroupingButton model={model} on={snap.grouping} />}
        </div>
      )}
    </div>
  );
}

function TabBar({ model, snap }: { model: DecisionInboxModel; snap: InboxSnapshot }) {
  const bar = useRef<HTMLDivElement>(null);
  const [line, setLine] = useState<{ left: number; width: number } | null>(null);
  const count = (t: Tab) => {
    if (t === 'needsYou') { const a = snap.needsYou.filter(isAsk).length; return a > 0 ? a : snap.needsYou.length - a; }
    return t === 'inProgress' ? snap.inProgress.length : snap.done.length;
  };
  useLayoutEffect(() => {
    const el = bar.current?.querySelector<HTMLElement>(`[data-tab="${snap.tab}"]`);
    if (el) setLine(l => l && l.left === el.offsetLeft && l.width === el.offsetWidth ? l : { left: el.offsetLeft, width: el.offsetWidth });
  });
  return (
    <div className="ib-tabs" ref={bar}>
      {TABS.map(t => {
        const on = snap.tab === t, n = count(t);
        return (
          <button type="button" key={t} data-tab={t} className={'ib-tab' + (on ? ' on' : '')}
                  onClick={() => { model.setTab(t); model.setToolFilter(undefined); }}>
            <span className="ib-tab-label">
              {TAB_TITLE[t]}
              {n > 0 && t !== 'done' && <span className={'ib-tab-count' + (on && t === 'needsYou' ? ' hot' : '')}>{n}</span>}
            </span>
          </button>
        );
      })}
      {line && <span className="ib-tab-line" style={{ left: line.left, width: line.width }} />}
    </div>
  );
}

function DecisionRow({ decision: d, focused, sending, error, onOpen, onMenu }: {
  decision: Decision; focused: boolean; sending: boolean; error?: string; onOpen: () => void; onMenu: (e: React.MouseEvent) => void;
}) {
  // "@nick · Grok · workspace": the agent too when the session goes by a nickname.
  const parts = [senderName(d)];
  if (d.nickname && d.tool) parts.push(toolDisplayName(d.tool));
  if (d.workspace) parts.push(d.workspace);
  return (
    <div className={'ib-row' + (focused ? ' focused' : '')} data-id={d.id} role="button" onClick={onOpen} onContextMenu={onMenu}>
      <span className="ib-dot" style={{ background: d.unread ? 'var(--accent)' : 'transparent' }} />
      <SenderMark tool={d.tool} kind={d.kind} size={30} />
      <div className="ib-row-text">
        <div className="ib-row-l1">
          <span className={'ib-subject' + (d.unread ? '' : ' read')}>{d.subject}</span>
          {d.kind !== 'turnDone' && (
            <span className="ib-kind" style={{ color: kindTint(d.kind), '--ib-tint': kindTint(d.kind) } as React.CSSProperties}>
              <KindSymbol name={KIND_SYMBOL[d.kind]} size={11.5} weight={700} style={{ marginRight: 1 }} />{KIND_LABEL[d.kind]}
            </span>
          )}
          <span className="ib-spacer" />
          {sending && <span className="ib-spin mini" />}
          {d.deadline != null && <Countdown deadline={d.deadline} className="row" />}
          <PriorityBars priority={d.priority} />
          <span className="ib-time">{relative(d.at)}</span>
        </div>
        <div className="ib-row-l2">
          <span className="ib-sender">{parts.join(' · ')}</span>{'  '}
          {error ? <span style={{ color: RED }}>{error}</span> : <span className="ib-preview">{d.preview}</span>}
        </div>
      </div>
    </div>
  );
}

/** Above the turns that finished lately, under what waits on the user. */
function JustFinishedHeader({ afterAsks }: { afterAsks: boolean }) {
  return (
    <div className="ib-fresh" style={{ paddingTop: afterAsks ? 16 : 4 }}
         title="Turns that ended in the last day, unread. They move to Done after a day.">
      <span>Just finished</span><span className="ib-fresh-rule" />
    </div>
  );
}

function InboxEmpty({ model, snap }: { model: DecisionInboxModel; snap: InboxSnapshot }) {
  const [gid] = useState(() => 'ib-zero-g' + maskSeq++);
  const [symbol, title, subtitle] = {
    needsYou: ['checkmark.circle', 'Inbox zero', 'Nothing needs you right now. Questions, approvals and finished work will land here.'],
    inProgress: ['moon.zzz', 'All quiet', 'No agent is working. Start one with ⌘N.'.replace('⌘', modKey === '⌘' ? '⌘' : 'Ctrl+')],
    done: ['tray', 'Nothing yet', 'What you answer or put away shows up here.'],
  }[snap.tab];
  return (
    <div className="ib-empty">
      <div className="ib-empty-art">
        <span className="ib-empty-glow" />
        {symbol === 'checkmark.circle'
          // 44 pt light, hierarchical, accent fading to 0.6 downwards: as measured off the Mac.
          ? <svg className="ib-empty-symbol" width="48" height="48" viewBox="-24 -24 48 48" style={{ transform: 'translate(0.3px, -1.2px)', opacity: 1 }} aria-hidden>
              <defs><linearGradient id={gid} x1="0" y1="0" x2="0" y2="1"><stop offset="0" stopColor="var(--accent)" /><stop offset="1" stopColor="var(--accent)" stopOpacity="0.6" /></linearGradient></defs>
              <circle r="20.4" fill="none" stroke={`url(#${gid})`} strokeOpacity="0.5" strokeWidth="2" />
              <path d="M-9.35 1.55-2.5 9.7 8.8-7.8" fill="none" stroke={`url(#${gid})`} strokeWidth="2.5" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          : <SF name={symbol} size={44} weight={300} className="ib-empty-symbol" />}
      </div>
      <div className="ib-empty-title">{title}</div>
      <div className="ib-empty-sub">{subtitle}</div>
      {snap.tab === 'needsYou' && snap.inProgress.length > 0 && (
        <button type="button" className="ib-atwork" onClick={() => model.setTab('inProgress')}>
          {snap.inProgress.length} agents at work <SF name="arrow.right" size={11} weight={600} />
        </button>
      )}
    </div>
  );
}

// ── the reader ──

/** "24 hours (Recommended)": the agent's own pick, shown as a tag. */
export function recommended(label: string): { label: string; is: boolean } {
  for (const mark of [' (Recommended)', ' (recommended)']) if (label.endsWith(mark)) return { label: label.slice(0, -mark.length), is: true };
  return { label, is: false };
}

function DecisionReader({ model, snap, decision: d }: { model: DecisionInboxModel; snap: InboxSnapshot; decision: Decision }) {
  const detail = snap.details[d.id];
  const busy = snap.sending.has(d.id);
  const [showEarlier, setShowEarlier] = useState(false);
  // Picks belong to the round they were made on: another round (even as
  // many questions) starts over, and the answer names it.
  // Answers in words go with them, by question (takesWords).
  const [picked0, setPicked] = useState<{ round: TranscriptQuestion[]; picks: number[][]; texts: (string | undefined)[] }>(
    () => ({ round: detail?.questions ?? [], picks: (detail?.questions ?? []).map(() => []), texts: [] }));
  const [draft, setDraft] = useState('');
  const [composerFocused, setComposerFocused] = useState(false);
  const root = useRef<HTMLDivElement>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const qs = detail?.questions ?? [];
  const prompt = detail?.prompt;

  const sameRound = DecisionInboxModel.sameRound(qs, picked0.round);
  const picks = sameRound ? picked0.picks : qs.map(() => [] as number[]);
  const texts = sameRound ? picked0.texts : [];
  const pickedRound = sameRound ? picked0.round : qs;
  useEffect(() => { if (!sameRound) setPicked({ round: qs, picks: qs.map(() => []), texts: [] }); });
  const worded = model.takesWords(d.id);

  const needsComposer = d.kind === 'turnDone' || d.kind === 'taskAsk' || d.kind === 'failure'
    || (d.kind === 'question' && !!detail && qs.length === 0 && !prompt);
  useEffect(() => {
    if (needsComposer) field.current?.focus(); else root.current?.focus({ preventScroll: true });
  }, []);   // eslint-disable-line react-hooks/exhaustive-deps

  const focusComposer = () => field.current?.focus();
  const openChat = () => { if (d.sessionID) model.host?.openChat(d.sessionID); };
  const picked = (q: number, o: number) => !!picks[q]?.includes(o);
  const toggle = (q: number, o: number, multi: boolean) => {
    if (busy) return;
    setPicked(cur => {
      const same = DecisionInboxModel.sameRound(qs, cur.round);
      const p = same ? cur.picks : qs.map(() => [] as number[]);
      const n = p.length > q ? [...p] : [...p, ...Array.from({ length: q + 1 - p.length }, () => [] as number[])];
      n[q] = multi ? (n[q].includes(o) ? n[q].filter(x => x !== o) : [...n[q], o]) : [o];
      const t = same ? [...cur.texts] : [];
      if (!multi) t[q] = undefined;     // an option instead of words
      return { round: qs, picks: n, texts: t };
    });
  };
  /** Question q answered in words: typing replaces a single-select's pick. */
  const setText = (q: number, text: string, multi: boolean) => {
    if (busy) return;
    setPicked(cur => {
      const same = DecisionInboxModel.sameRound(qs, cur.round);
      const n = same ? [...cur.picks] : qs.map(() => [] as number[]);
      const t = same ? [...cur.texts] : [];
      t[q] = text;
      if (!multi && text.trim() && q < n.length) n[q] = [];
      return { round: qs, picks: n, texts: t };
    });
  };
  /** Question q's answer in words, if typed. */
  const words = (q: number): string | null => (worded && texts[q]?.trim()) || null;
  const answerTexts = qs.map((_, i) => words(i));
  const answered = qs.length > 0 && picks.length === qs.length
    && qs.every((q, i) => q.multiSelect || picks[i].length > 0 || words(i) != null);
  const send = (text: string) => { if (busy) return; void model.reply(d.id, text).then(ok => { if (ok) setDraft(''); }); };
  const pickNumber = (n: number) => {
    if (qs.length === 1) { if (n <= qs[0].options.length) toggle(0, n - 1, qs[0].multiSelect); }
    else if (prompt && prompt.kind === 'picker' && !prompt.partial && prompt.options.some(o => o.index === n)) void model.pick(d.id, n);
    else if (d.kind === 'consent' && n <= d.choices.length) model.choose(d.id, n - 1);
  };
  /** What ↵ does. */
  const primary = (): (() => void) | undefined => {
    if (qs.length) return answered ? () => { void model.answer(d.id, picks, pickedRound, answerTexts); } : undefined;
    if (prompt) {
      if (prompt.kind === 'trust' && prompt.canAnswerTrust) return () => { void model.pick(d.id, 0); };
      const h = prompt.kind === 'picker' ? cardHighlight(prompt) : undefined;
      if (h != null) return () => { void model.pick(d.id, h); };
    }
    if (d.kind === 'signIn' && d.sessionID) return openChat;
    if (needsComposer) return focusComposer;
    return undefined;
  };

  const onKey = (e: React.KeyboardEvent) => {
    if (composerFocused) return;
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    // Enter on a focused button (Decline, Back, …) is that button's, never ↵'s primary.
    if (keyOwnedByControl(e, e.currentTarget)) return;
    const k = e.key;
    if (k === 'Escape') model.close();
    else if (k === 'ArrowUp' || k === 'k') model.step(-1);
    else if (k === 'ArrowDown' || k === 'j') model.step(1);
    else if (k === 'e') { if (d.kind === 'consent') return; model.dismiss(d.id); }
    else if (k === 'o') { if (!d.sessionID) return; openChat(); }
    else if (k === 'r') { if (!needsComposer) return; focusComposer(); }
    else if (k === 'Enter') primary()?.();
    else if (/^[1-9]$/.test(k)) pickNumber(+k);
    else return;
    e.preventDefault();
  };

  const err = snap.errors[d.id];
  return (
    <div className="ib-reader" ref={root} tabIndex={0} onKeyDown={onKey}>
      <div className="ib-topbar">
        <button type="button" className="ib-back" title="Back to the inbox (esc)" onClick={() => model.close()}>
          {/* chevron.left, 12 pt semibold, inked and advanced as the Mac's */}
          <svg width="10" height="12" viewBox="0 0 10 12" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round"
               strokeLinejoin="round" style={{ overflow: 'visible', flexShrink: 0 }} aria-hidden><path d="M6.1 2.4 1.9 6.75 6.1 11.1" /></svg>
          <span>Inbox</span>
        </button>
        <span className="ib-slash">/</span>
        <span className="ib-crumb">{d.subject}</span>
        <span className="ib-spacer" />
        <IconButton symbol="chevron.up" help="Previous (k)" onClick={() => model.step(-1)} />
        <IconButton symbol="chevron.down" help="Next (j)" onClick={() => model.step(1)} />
        {d.sessionID && <IconButton symbol="bubble.left.and.text.bubble.right" help="Open the session (o)" onClick={openChat} />}
        {d.kind !== 'consent' && snap.tab === 'needsYou' && <IconButton symbol="checkmark" help="Mark as done (e)" onClick={() => model.dismiss(d.id)} />}
      </div>
      <div className="ib-rule full" />
      <div className="ib-reader-body">
        <div className="ib-scroll">
          <div className="ib-column">
            <div className="ib-titleblock">
              <h1 className="ib-title selectable">{d.subject}</h1>
              <div className="ib-chips">
                <Chip text={KIND_LABEL[d.kind]} symbol={KIND_SYMBOL[d.kind]} tint={kindTint(d.kind)} />
                <Chip text={PRIORITY_LABEL[d.priority]} leading={<PriorityBars priority={d.priority} />} />
                {d.workspace && <Chip text={d.workspace} symbol="shippingbox" />}
                {d.deadline != null && <Chip text="" leading={<Countdown deadline={d.deadline} className="chip" />} />}
              </div>
            </div>
            {detail && detail.earlier.length > 0 && (
              <Earlier items={detail.earlier} decision={d} open={showEarlier} toggle={() => setShowEarlier(v => !v)} />
            )}
            <div className="ib-letter">
              <div className="ib-letter-head">
                <SenderMark tool={d.tool} kind={d.kind} size={28} />
                <div className="ib-letter-who">
                  <div className="ib-letter-name">{senderName(d)}</div>
                  <div className="ib-letter-date">{letterDate(detail?.messageAt ?? d.at)}</div>
                </div>
                <span className="ib-spacer" />
                {snap.loading.has(d.id) && <span className="ib-spin" />}
              </div>
              <LetterContent model={model} decision={d} snap={snap} busy={busy} picked={picked} toggle={toggle}
                             words={worded ? { texts, set: setText, submit: () => primary()?.() } : undefined} />
            </div>
            {err && <div className="ib-error"><SF name="exclamationmark.triangle.fill" size={12.5} weight={500} /> {err}</div>}
            <div style={{ height: needsComposer ? 190 : 90, flexShrink: 0 }} />
          </div>
        </div>
        <div className="ib-action-area">
          {needsComposer ? (
            <div className={'ib-composer' + (composerFocused ? ' focused' : '')}>
              {/* Locked while its reply waits to go in: what was typed meanwhile
                  was never sent, and went with the reader once the reply resolved it
                  (Finding: "Delayed local inbox delivery erases edits made while a
                  reply is pending"). */}
              <textarea ref={field} className="ib-field" rows={1} value={draft} placeholder={`Reply to ${senderName(d)}…`}
                        disabled={busy}
                        onFocus={() => setComposerFocused(true)} onBlur={() => setComposerFocused(false)}
                        onChange={e => { setDraft(e.target.value); autoGrow(e.target); }}
                        onKeyDown={e => {
                          if (e.key === 'Enter' && !composing(e) && (e.metaKey || e.ctrlKey)) { e.preventDefault(); if (draft.trim()) send(draft); }
                          else if (e.key === 'Escape') { e.preventDefault(); field.current?.blur(); root.current?.focus({ preventScroll: true }); }
                        }} />
              <div className="ib-composer-row">
                {d.kind === 'failure' && <QuickReply title="Try again" disabled={busy} onClick={() => send('Please try again.')} />}
                {d.kind === 'turnDone' && <QuickReply title="Continue" disabled={busy} onClick={() => send('Continue.')} />}
                <span className="ib-spacer" />
                {snap.tab === 'needsYou' && <PillButton title="Done" k="E" primary={false} onClick={() => model.dismiss(d.id)} />}
                <PillButton title={d.kind === 'taskAsk' ? 'Answer' : 'Reply'} k={modKey === '⌘' ? '⌘↵' : 'Ctrl↵'} busy={busy}
                            disabled={!draft.trim()} onClick={() => send(draft)} />
              </div>
            </div>
          ) : (
            <div className="ib-bar">
              <ActionButtons model={model} decision={d} snap={snap} busy={busy} answered={answered} picks={picks} round={pickedRound} texts={answerTexts} />
            </div>
          )}
        </div>
      </div>
    </div>
  );
}

function autoGrow(t: HTMLTextAreaElement) {
  t.style.height = 'auto';
  const line = 17.5;
  t.style.height = Math.min(t.scrollHeight, line * 8) + 'px';
}

/** The reader bar's symbols at 12.5 pt medium, drawn in the button's own
 *  30 × 30 box where the Mac's land (measured off its render): Lucide's
 *  versions sit smaller and thinner. */
const BAR_GLYPH: Record<string, React.ReactNode> = {
  'chevron.up': <path d="M10.75 18.25 15.5 13.25 20.25 18.25" />,
  'chevron.down': <path d="M10.75 13.25 15.5 18.25 20.25 13.25" />,
  'checkmark': <path d="M10.75 16.75 14.25 20.25 20.25 11.25" />,
  'bubble.left.and.text.bubble.right': <>
    <path d="M9 9.6h6.6a2.4 2.4 0 0 1 2.4 2.4v1H14a2 2 0 0 0-2 2v3H10l-1.6 2v-2A2.4 2.4 0 0 1 6.6 15.6V12A2.4 2.4 0 0 1 9 9.6Z" />
    <path d="M14.2 13.6h7a1.8 1.8 0 0 1 1.8 1.8v3.6a1.8 1.8 0 0 1-1.8 1.8h-.6v1.9l-1.9-1.9h-4.5a1.8 1.8 0 0 1-1.8-1.8v-3.6a1.8 1.8 0 0 1 1.8-1.8Z" />
    <path d="M15.4 16.1h4.6M15.4 18.2h4.6" />
  </>,
};

function IconButton({ symbol, help, onClick }: { symbol: string; help: string; onClick: () => void }) {
  const g = BAR_GLYPH[symbol];
  return (
    <button type="button" className="ib-iconbtn" title={help} onClick={onClick}>
      {g ? <svg width="30" height="30" viewBox="0 0 30 30" fill="none" stroke="currentColor" strokeWidth={symbol.startsWith('bubble') ? 1.25 : 1.5}
                strokeLinecap="round" strokeLinejoin="round" aria-hidden>{g}</svg>
         : <SF name={symbol} size={12.5} weight={500} />}
    </button>
  );
}

function QuickReply({ title, disabled, onClick }: { title: string; disabled?: boolean; onClick: () => void }) {
  return <button type="button" className="ib-quick" disabled={disabled} onClick={onClick}>{title}</button>;
}

function Earlier({ items, decision: d, open, toggle }: { items: TranscriptItem[]; decision: Decision; open: boolean; toggle: () => void }) {
  return (
    <div className="ib-earlier">
      <button type="button" className="ib-earlier-toggle" onClick={toggle}>
        <SF name="chevron.right" size={10} weight={700} style={{ transform: open ? 'rotate(90deg)' : undefined, transition: 'transform .2s' }} />
        <span>{items.length} earlier messages</span>
      </button>
      {open && (
        <div className="ib-earlier-list">
          {items.map((it, i) => {
            const mine = it.kind.t === 'userText';
            const text = it.kind.t === 'userText' || it.kind.t === 'assistantText' ? it.kind.text : '';
            return (
              <React.Fragment key={i}>
                <div className="ib-earlier-row">
                  {mine ? <span className="ib-you"><SF name="person.fill" size={10} /></span> : <SenderMark tool={d.tool} kind={d.kind} size={22} />}
                  <div className="ib-earlier-text">
                    <div className="ib-earlier-name">{mine ? 'You' : senderName(d)}</div>
                    <div className="ib-earlier-line">{DecisionInboxModel.oneLine(text)}</div>
                  </div>
                </div>
                {i < items.length - 1 && <div className="ib-earlier-rule" />}
              </React.Fragment>
            );
          })}
        </div>
      )}
    </div>
  );
}

/** The questions' fields for an answer in words, when the agent takes one. */
interface WordsFields { texts: (string | undefined)[]; set: (q: number, text: string, multi: boolean) => void; submit: () => void }

function LetterContent({ model, decision: d, snap, busy, picked, toggle, words }: {
  model: DecisionInboxModel; decision: Decision; snap: InboxSnapshot; busy: boolean;
  picked: (q: number, o: number) => boolean; toggle: (q: number, o: number, multi: boolean) => void; words?: WordsFields;
}) {
  const detail = snap.details[d.id];
  if (d.kind === 'consent') {
    const c = model.host?.consents().find(x => 'c:' + x.id === d.id);
    return <div className="ib-consent selectable">{c?.message ?? d.preview}</div>;
  }
  if (d.kind === 'taskAsk') {
    const t = model.host?.tasks().find(x => x.id === d.taskID);
    return <Markdown text={t?.pendingQuestion ?? d.preview} />;
  }
  return (
    <>
      {detail?.message ? <Markdown text={detail.message} />
        : !detail ? <div className="ib-preview-body">{d.preview}</div> : null}
      {detail?.charts.map((c, i) => <DisplayCard key={i} req={c} />)}
      {detail && detail.questions.length > 0 ? <Questions qs={detail.questions} picked={picked} toggle={toggle} words={words} busy={busy} />
        : detail?.prompt ? <PromptView p={detail.prompt} busy={busy} onPick={i => { void model.pick(d.id, i); }} />
        : (d.kind === 'failure' || d.kind === 'signIn') ? (
          <div className="ib-failure">
            {detail?.failure ? <>
              <div className="ib-q">{failureHeadline(detail.failure)}</div>
              {detail.failure.detail && <div className="ib-failure-detail">{detail.failure.detail}</div>}
            </> : <div className="ib-preview-body">{d.preview}</div>}
          </div>
        ) : null}
    </>
  );
}

// Questions: each with its options, numbered like the keys that pick them.
function Questions({ qs, picked, toggle, words, busy }: {
  qs: TranscriptQuestion[]; picked: (q: number, o: number) => boolean; toggle: (q: number, o: number, multi: boolean) => void;
  words?: WordsFields; busy?: boolean;
}) {
  return (
    <div className="ib-questions">
      {qs.map((q, qi) => (
        <div key={qi} className="ib-question">
          {q.header && <div className="ib-qheader">{q.header.toUpperCase()}</div>}
          <div className="ib-q">{renderInline(q.question)}</div>
          {q.multiSelect && <div className="ib-meta">Pick any that apply</div>}
          <div className="ib-options">
            {q.options.map((o, oi) => {
              const rec = recommended(o.label);
              return <OptionRow key={oi} number={qs.length === 1 ? oi + 1 : undefined} label={rec.label} detail={o.description}
                                selected={picked(qi, oi)} multi={q.multiSelect} suggested={rec.is} onClick={() => toggle(qi, oi, q.multiSelect)} />;
            })}
          </div>
          {words && <WordsField value={words.texts[qi] ?? ''} disabled={!!busy}
                                onChange={t => words.set(qi, t, q.multiSelect)} onSubmit={words.submit} />}
        </div>
      ))}
    </div>
  );
}

/** The question answered in words: the agent's picker's own row for it
 *  ("Type something else"). Its keys are its own: letters and digits never
 *  reach the reader's shortcuts; Return sends, as ↵ does. */
function WordsField({ value, disabled, onChange, onSubmit }: { value: string; disabled: boolean; onChange: (t: string) => void; onSubmit: () => void }) {
  return (
    <input type="text" className="ib-words" value={value} placeholder="Type something else…" disabled={disabled}
           onChange={e => onChange(e.target.value)}
           onKeyDown={e => {
             if (e.key === 'Escape') { (e.currentTarget.closest('.ib-reader') as HTMLElement | null)?.focus({ preventScroll: true }); e.preventDefault(); e.stopPropagation(); return; }
             e.stopPropagation();
             if (e.key === 'Enter' && !composing(e) && !(e.metaKey || e.ctrlKey || e.altKey)) { e.preventDefault(); onSubmit(); }
           }} />
  );
}

function PromptView({ p, busy, onPick }: { p: TerminalPrompt; busy: boolean; onPick: (i: number) => void }) {
  const h = cardHighlight(p);
  return (
    <div className="ib-prompt">
      <div className="ib-q">{promptHeadline(p)}</div>
      {p.detail && <pre className="ib-cmd selectable">{p.detail}</pre>}
      {p.kind === 'picker' && !p.partial && p.options.length > 0 ? (
        <div className="ib-options">
          {cardOptions(p).map(o => (
            <OptionRow key={o.index} number={o.index} label={o.label} detail={o.detail ?? ''} selected={false} multi={false}
                       suggested={o.index === h} caution={isBlanketApproval(o.label)} disabled={busy} onClick={() => onPick(o.index)} />
          ))}
        </div>
      ) : p.kind === 'trust' && p.canAnswerTrust ? null : (
        <div className="ib-answered-there">This one is answered in its session.</div>
      )}
    </div>
  );
}

/** One answer to pick: its number (the key), its words, what it means. */
function OptionRow({ number, label, detail, selected, multi, suggested, caution, disabled, onClick }: {
  number?: number; label: string; detail?: string; selected: boolean; multi: boolean; suggested?: boolean; caution?: boolean; disabled?: boolean; onClick: () => void;
}) {
  return (
    <button type="button" className={'ib-option' + (selected ? ' selected' : '')} disabled={disabled} onClick={onClick}>
      <span className="ib-marker">
        {multi ? <span className={'ib-check' + (selected ? ' on' : '')}>{selected && <SF name="checkmark" size={10} weight={700} color="#fff" />}</span>
          : number != null ? <span className={'ib-numcircle' + (selected ? ' on' : '')}>{number}</span>
          : <span className={'ib-radio' + (selected ? ' on' : '')} />}
      </span>
      <span className="ib-option-text">
        <span className="ib-option-line">
          <span className="ib-option-label" style={caution ? { color: ORANGE } : undefined}>{label}</span>
          {suggested && <span className="ib-suggested">Suggested</span>}
        </span>
        {detail && <span className="ib-option-detail">{detail}</span>}
      </span>
    </button>
  );
}

function ActionButtons({ model, decision: d, snap, busy, answered, picks, round, texts }: {
  model: DecisionInboxModel; decision: Decision; snap: InboxSnapshot; busy: boolean; answered: boolean; picks: number[][]; round: TranscriptQuestion[];
  texts: (string | null)[];
}) {
  const detail = snap.details[d.id];
  const chat = d.sessionID
    ? <PillButton title="Open session" k="O" primary={false} onClick={() => model.host?.openChat(d.sessionID!)} /> : null;
  if (detail && detail.questions.length > 0) {
    const qs = detail.questions;
    return <>
      {answered ? <PillButton title="Send answer" k="↵" busy={busy} onClick={() => { void model.answer(d.id, picks, round, texts); }} />
        : <span className="ib-pickhint">Pick an answer{qs.length === 1 && <Keycap k={`1–${qs[0].options.length}`} />}</span>}
      {chat}
    </>;
  }
  if (detail?.prompt) {
    const p = detail.prompt;
    const h = p.kind === 'picker' ? cardHighlight(p) : undefined;
    const o = h != null ? p.options.find(x => x.index === h) : undefined;
    return <>
      {p.kind === 'trust' && p.canAnswerTrust
        ? <PillButton title="Trust this folder" k="↵" busy={busy} onClick={() => { void model.pick(d.id, 0); }} />
        : o ? <PillButton title={o.label} k="↵" busy={busy} onClick={() => { void model.pick(d.id, h!); }} /> : null}
      <PillButton title="Decline" primary={false} disabled={busy} onClick={() => { void model.decline(d.id); }} />
      {chat}
    </>;
  }
  if (d.kind === 'consent') {
    return <>{d.choices.map((c, i) => (
      <PillButton key={i} title={c} k={String(i + 1)} primary={i !== d.denyIndex} tint={RED} onClick={() => model.choose(d.id, i)} />
    ))}</>;
  }
  if (d.kind === 'signIn') return <PillButton title="Sign in" k="↵" onClick={() => { if (d.sessionID) model.host?.openChat(d.sessionID); }} />;
  return <>{snap.loading.has(d.id) && <span className="ib-spin" style={{ margin: '0 12px' }} />}{chat}</>;
}

// ── sidebar ──

/** The sidebar's "Inbox" row (InboxNavSection): its badge is what waits on
 *  the user, else what just finished. */
export function InboxNavRow({ model, selected, onShow }: { model: DecisionInboxModel; selected: boolean; onShow: () => void }) {
  const snap = useInbox(model);
  const asks = snap.needsYou.filter(isAsk).length;
  const count = asks > 0 ? asks : snap.needsYou.length - asks;
  return (
    <button type="button" className={'ib-nav' + (selected ? ' selected' : '')} onClick={onShow}>
      <SF name="tray.full" size={12.5} weight={500} className="ib-nav-icon" />
      <span className="ib-nav-title">Inbox</span>
      <span className="ib-spacer" />
      {count > 0 && <span className={'ib-nav-badge' + (asks > 0 ? ' hot' : '')}>{count}</span>}
    </button>
  );
}
