// The inbox's list where messages share an answer: the group's row, its
// messages under it on a branch line, the bar that answers them all, and the
// note that says so with its Undo. A port of DecisionGroupViews.swift.

import React, { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { SF } from '../../ui/icons';
import { AgentAvatar } from '../sidebar/AgentAvatar';
import { modKey } from '../../platform';
import { composing } from '../../ui/keys';
import type { Decision, DecisionDetail, DecisionInboxModel, InboxSnapshot } from './model';
import {
  GROUP_TITLE, batchSaid, closingQuestion, groupAt, groupPriority, groupUnread, takesReply,
  type DecisionGroup, type GroupAction, type GroupKind,
} from './groups';
import { DecisionInboxModel as Model } from './model';
import { Keycap, PillButton, PriorityBars, relative, senderName } from './InboxView';

/** A folded group: whose messages, what they share, how many. */
export function DecisionGroupRow({ group: g, open, focused, onToggle }: {
  group: DecisionGroup; open: boolean; focused: boolean; onToggle: () => void;
}) {
  // The question they all ask, else whose they are.
  const first = g.members[0]?.preview;
  const shared = g.kind === 'question' && first ? first : g.members.map(d => d.subject).join(' · ');
  return (
    <div className={'ib-row ib-grow' + (focused ? ' focused' : '')} data-id={g.id} role="button" aria-expanded={open} onClick={onToggle}>
      <span className="ib-dot" style={{ background: groupUnread(g) ? 'var(--accent)' : 'transparent' }} />
      <GroupMarks members={g.members} />
      <div className="ib-row-text">
        <div className="ib-row-l1">
          <span className="ib-subject">{GROUP_TITLE[g.kind]}</span>
          <span className="ib-gcount">{g.members.length}</span>
          <span className="ib-spacer" />
          <PriorityBars priority={groupPriority(g)} />
          <span className="ib-time">{relative(groupAt(g))}</span>
        </div>
        <div className="ib-row-l2"><span className="ib-sender">{shared}</span></div>
      </div>
      <SF name="chevron.right" size={10} weight={600} className={'ib-gchev' + (open ? ' open' : '')} />
    </div>
  );
}

/** Up to three of its agents, one behind the other. */
function GroupMarks({ members }: { members: Decision[] }) {
  const tools = [...new Set(members.map(d => d.tool).filter((t): t is string => !!t))].slice(0, 3);
  const n = tools.length;
  const size = n === 1 ? 30 : 22;
  const step = n === 2 ? 8 : 4;
  return (
    <span className="ib-gmarks">
      {tools.map((tool, i) => i).reverse().map(i => {
        const off = n === 1 ? 0 : i * step - step * (n - 1) / 2;
        return (
          <span key={tools[i]} className="ib-gmark" style={{ transform: `translate(${off}px, ${off}px)` }}>
            {/* The Mac draws the window-coloured rim even for one agent (seen on a focused row). */}
            <span className="ib-gmark-back" style={{ borderRadius: (size + 3) * 0.3 }} />
            <AgentAvatar tool={tools[i]} size={size} />
          </span>
        );
      })}
    </span>
  );
}

/** One message inside its open group. */
export function DecisionMemberRow({ decision: d, kind, detail, error, last, focused, chosen, onChoose, onOpen, onMenu }: {
  decision: Decision; kind: GroupKind; detail?: DecisionDetail; error?: string; last: boolean; focused: boolean;
  chosen: boolean; onChoose: () => void; onOpen: () => void; onMenu: (e: React.MouseEvent) => void;
}) {
  const place = [senderName(d), ...(d.workspace ? [d.workspace] : [])].join(' · ');
  // An approval shows all it would do; a turn, the question it ended on.
  const what = kind === 'approval' && detail?.prompt
    ? <div className="ib-mcmd selectable">{detail.prompt.detail}</div>
    : <div className={'ib-mtext' + (kind === 'goAhead' ? ' three' : '')}>
        {kind === 'goAhead' ? (detail?.message != null ? closingQuestion(detail.message, Model.oneLine) : undefined) ?? d.preview : d.preview}
      </div>;
  return (
    <div className="ib-member" data-id={d.id}>
      <BranchLine last={last} />
      <div className={'ib-mrow' + (focused ? ' focused' : '')} role="button" onClick={onOpen} onContextMenu={onMenu}>
        <div className="ib-mbody" style={{ opacity: chosen ? 1 : 0.45 }}>
          {d.tool && <AgentAvatar tool={d.tool} size={20} />}
          <div className="ib-mtextcol">
            <div className="ib-ml1">
              <span className="ib-msubject">{d.subject}</span>
              <span className="ib-mplace">{place}</span>
              <span className="ib-spacer" />
              <span className="ib-mtime">{relative(d.at)}</span>
            </div>
            {what}
            {error && <div className="ib-merror"><TriangleFill size={11} /> {error}</div>}
          </div>
        </div>
        {/* Everything is in until something is left out: the marks show once they mean something. */}
        <button type="button" className={'ib-choose' + (chosen ? ' on' : ' off') + (focused ? ' shown' : '')}
                aria-label={chosen ? 'Leave this one out' : 'Include this one'} title={chosen ? 'Leave this one out' : 'Include this one'}
                onClick={e => { e.stopPropagation(); onChoose(); }}>
          <ChooseMark on={chosen} />
        </button>
      </div>
    </div>
  );
}

/** A trunk down the left with a rounded turn into the row (bend 18, radius 6). */
function BranchLine({ last }: { last: boolean }) {
  const ref = useRef<HTMLSpanElement>(null);
  const [h, setH] = useState(60);
  useLayoutEffect(() => {
    const el = ref.current?.parentElement;
    if (!el) return;
    const ro = new ResizeObserver(() => setH(el.getBoundingClientRect().height));
    ro.observe(el);
    return () => ro.disconnect();
  }, []);
  const bend = 18, r = 6, w = 14;
  const d = `M0.6 0 L0.6 ${bend - r} Q0.6 ${bend} ${0.6 + r} ${bend} L${w} ${bend}` + (last ? '' : ` M0.6 ${bend - r} L0.6 ${h}`);
  return (
    <span ref={ref} className="ib-branch">
      <svg width={w} height={h} aria-hidden><path d={d} fill="none" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" /></svg>
    </span>
  );
}

/** What to do with all of an open group's messages. */
export function DecisionGroupBar({ model, snap, group: g }: { model: DecisionInboxModel; snap: InboxSnapshot; group: DecisionGroup }) {
  const count = g.members.filter(d => !snap.skipped.has(d.id)).length;
  const reply = snap.groupReply?.id === g.id ? snap.groupReply.text : undefined;
  const title = (a: GroupAction) => {
    switch (a.t) {
      case 'done': return `Mark ${count} as done`;
      case 'pick': return `${a.label} · all ${count}`;
      case 'answer': return a.label;
      case 'reply': return g.kind === 'goAhead' ? `Go ahead · all ${count}` : `Try again · all ${count}`;
    }
  };
  const button = (key: string, text: string, run: () => void, o: { primary?: boolean; symbol?: React.ReactNode } = {}) => (
    <button type="button" key={key} className={'ib-gbtn' + (o.primary ? ' primary' : '')} onClick={e => { e.stopPropagation(); run(); }}>
      {o.symbol}<span>{text}</span>
    </button>
  );
  const sid = g.members[0]?.sessionID;
  return (
    <div className="ib-gbarwrap">
      {reply !== undefined ? <GroupComposer model={model} group={g} text={reply} count={count} /> : (
        <div className={'ib-gbar' + (count === 0 ? ' off' : '')} aria-disabled={count === 0}>
          {g.actions.map((a, i) => button('a' + i, title(a), () => model.answerGroup(g, a), { primary: i === 0 && g.kind !== 'question' }))}
          {g.kind === 'signIn' && sid && button('signin', 'Sign in', () => model.host?.openChat(sid), { primary: true })}
          {takesReply(g) && button('reply', 'Reply', () => model.setGroupReply({ id: g.id, text: '' }),
            { symbol: <SF name="text.bubble" size={12} weight={600} /> })}
          {g.kind !== 'finished' && button('done', 'Done', () => model.answerGroup(g, { t: 'done' }),
            { symbol: <SF name="checkmark" size={12} weight={600} /> })}
        </div>
      )}
    </div>
  );
}

function GroupComposer({ model, group: g, text, count }: { model: DecisionInboxModel; group: DecisionGroup; text: string; count: number }) {
  const ta = useRef<HTMLTextAreaElement>(null);
  const [focus, setFocus] = useState(false);
  useEffect(() => { ta.current?.focus(); }, []);
  useLayoutEffect(() => {
    const el = ta.current;
    if (!el) return;
    // One to six lines, as the Mac's axis: .vertical field grows.
    el.style.height = '0px';
    el.style.height = Math.min(el.scrollHeight, 6 * 17 + 22) + 'px';
  }, [text]);
  const blank = !text.trim();
  const send = () => { const t = text.trim(); if (t && count > 0) model.answerGroup(g, { t: 'reply', text: t }); };
  return (
    <div className={'ib-gcomposer' + (focus ? ' focused' : '')} onClick={e => e.stopPropagation()}>
      <textarea ref={ta} rows={1} value={text} placeholder={`Tell these ${count} agents what to do…`}
                onFocus={() => setFocus(true)} onBlur={() => setFocus(false)}
                onChange={e => model.setGroupReply({ id: g.id, text: e.target.value })}
                onKeyDown={e => {
                  e.stopPropagation();
                  if (e.key === 'Enter' && (e.metaKey || e.ctrlKey) && !composing(e)) { e.preventDefault(); send(); }
                  else if (e.key === 'Escape') { e.preventDefault(); model.setGroupReply(undefined); }
                }} />
      <div className="ib-gcomposer-foot">
        <button type="button" className="ib-gcancel" onClick={() => model.setGroupReply(undefined)}>Cancel</button>
        <span className="ib-spacer" />
        <PillButton title={`Reply to all ${count}`} k={`${modKey}↵`} disabled={count === 0 || blank} onClick={send} />
      </div>
    </div>
  );
}

/** "“Yes” to 4 agents   Undo" -- while it can be taken back, then while it goes out. */
export function InboxBatchNote({ model, snap }: { model: DecisionInboxModel; snap: InboxSnapshot }) {
  const b = snap.batch;
  if (!b) return null;
  return (
    <div className="ib-note" key={b.id}>
      {b.sending && b.left > 0 ? <span className="ib-spin" />
        : b.failed > 0 ? <span style={{ color: '#F76B15', display: 'inline-flex' }}><TriangleFill size={12} /></span>
        : <SF name="checkmark" size={14} weight={700} color="var(--accent)" />}
      <span className="ib-note-text">{batchSaid(b)}</span>
      {!b.sending && (
        <button type="button" className="ib-undo" onClick={() => model.undoBatch()}>
          <span>Undo</span><Keycap k="Z" />
        </button>
      )}
    </div>
  );
}

/** The header's switch: group what one answer settles (rectangle.stack). */
export function GroupingButton({ model, on }: { model: DecisionInboxModel; on: boolean }) {
  return (
    <button type="button" className={'ib-grouping' + (on ? ' on' : '')} aria-pressed={on}
            title="Group messages one answer settles" aria-label="Group messages one answer settles"
            onClick={() => model.setGrouping(!on)}>
      {/* SF rectangle.stack: a card, with two narrower edges stacked above it. */}
      <svg width="14" height="13" viewBox="0 0 14 13" fill="none" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" aria-hidden>
        <rect x="1.2" y="5.2" width="11.6" height="7" rx="1.8" />
        <path d="M2.6 3.1h8.8M4.1 1h5.8" />
      </svg>
    </button>
  );
}

/** checkmark.circle.fill (the check cut out) / circle, at 14 pt. */
function ChooseMark({ on }: { on: boolean }) {
  return on ? (
    <svg width="15" height="15" viewBox="0 0 16 16" aria-hidden>
      <circle cx="8" cy="8" r="7.2" fill="currentColor" />
      <path d="M4.9 8.2l2.1 2.2 4-4.6" fill="none" stroke="var(--ac-canvas)" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  ) : (
    <svg width="15" height="15" viewBox="0 0 16 16" aria-hidden><circle cx="8" cy="8" r="6.6" fill="none" stroke="currentColor" strokeWidth="1.2" /></svg>
  );
}

/** exclamationmark.triangle.fill: a filled triangle, the mark cut out. */
function TriangleFill({ size }: { size: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 16 16" aria-hidden style={{ flexShrink: 0 }}>
      <path d="M8 1.4c.5 0 .9.3 1.2.7l5.9 10.6c.5.9-.1 2-1.2 2H2.1c-1 0-1.7-1.1-1.2-2L6.8 2.1c.3-.4.7-.7 1.2-.7Z" fill="currentColor" />
      <path d="M8 5.3v4" stroke="var(--ac-canvas)" strokeWidth="1.6" strokeLinecap="round" />
      <circle cx="8" cy="11.6" r=".95" fill="var(--ac-canvas)" />
    </svg>
  );
}
