// Above the composer: the agents this one started, as a tree
// (SubagentsPanel.swift). Each says what it's doing now; once done, only its
// answer stays. Folds to its header.

import React, { useEffect, useState, useSyncExternalStore } from 'react';
import { SF } from '../../../ui/icons';
import { cx } from '../../../ui/kit';
import { Markdown } from './Markdown';
import {
  currentSubagents, subagentTree, subagentTint, stateName, stepCategory, did, doing, nowDoing, outcome, duration, elapsed,
  type Subagent, type SubagentState, type SubagentStep, type SubagentsModel,
} from './subagents';
import { CATEGORY_SYMBOL } from './rows';
import './subagents.css';

const EXPANDED_KEY = 'sessions.subagentsExpanded';
const INDENT = 22;
const LINE = 28;
const STEP_LINE = 21;

function readExpanded(): boolean {
  try { return localStorage.getItem(EXPANDED_KEY) !== '0'; } catch { return true; }
}

/** The machine's "now" (ms), ticking each second while `live`. */
function useMachineNow(offset: number, live: boolean): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    setNow(Date.now());
    if (!live) return;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [live]);
  return now + offset;
}

export function SubagentsPanel({ model, since }: { model: SubagentsModel; since: number | undefined }) {
  const snap = useSyncExternalStore(model.subscribe, model.get);
  const [expanded, setExpanded] = useState(readExpanded);
  const [opened, setOpened] = useState<ReadonlySet<string>>(() => new Set());
  const shown = currentSubagents(snap.agents, since);
  if (!shown.length) return null;
  const toggle = () => {
    const on = !expanded;
    setExpanded(on);
    try { localStorage.setItem(EXPANDED_KEY, on ? '1' : '0'); } catch { /* private mode */ }
  };
  const open = (id: string) => setOpened(o => {
    const n = new Set(o);
    if (!n.delete(id)) n.add(id);
    return n;
  });
  return (
    <section className="sa-card" aria-label="Subagents">
      <Header shown={shown} expanded={expanded} onToggle={toggle} />
      {expanded && <>
        <Tree shown={shown} offset={snap.clockOffset} opened={opened} onOpen={open} />
        <Totals shown={shown} offset={snap.clockOffset} />
      </>}
    </section>
  );
}

/** arrow.triangle.branch: one stem splitting into two arrows (Lucide's
 *  nearest is a git branch, which reads as something else). */
function SplitGlyph({ size, color = 'currentColor' }: { size: number; color?: string }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth={2.4}
         strokeLinecap="round" strokeLinejoin="round" aria-hidden>
      <path d="M12 23v-9L4 5" />
      <path d="M12 14L20 5" />
      <path d="M3 11V4h7" />
      <path d="M21 11V4h-7" />
    </svg>
  );
}

/** exclamationmark: the bare mark (Lucide's is in a circle). */
function Bang({ size, color }: { size: number; color: string }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke={color} strokeWidth={3.4} strokeLinecap="round" aria-hidden>
      <path d="M12 3.5v11" /><path d="M12 20.5h.01" />
    </svg>
  );
}

// ── Header ──

/** Folded, the header says what's going on. */
export function subtitle(shown: Subagent[], expanded: boolean): string {
  if (!expanded) {
    const busy = [...shown].reverse().find(a => a.state === 'running');
    if (busy) return busy.title + ' · ' + nowDoing(busy);
  }
  if (shown.length === 1) return shown[0].title;
  return `${shown.filter(a => a.state !== 'running').length} of ${shown.length} done`;
}

function Header({ shown, expanded, onToggle }: { shown: Subagent[]; expanded: boolean; onToggle: () => void }) {
  return (
    <button type="button" className="sa-head" onClick={onToggle} aria-expanded={expanded}>
      <span className="sa-badge"><SplitGlyph size={12} /></span>
      <span className="sa-headtext">
        <span className="sa-headtitle">Subagents</span>
        <span className="sa-headsub">{subtitle(shown, expanded)}</span>
      </span>
      <Pill shown={shown} />
      <span className={cx('sa-headchev', !expanded && 'folded')}><SF name="chevron.down" size={10} weight={600} /></span>
    </button>
  );
}

function Pill({ shown }: { shown: Subagent[] }) {
  const busy = shown.filter(a => a.state === 'running').length;
  const failed = shown.some(a => a.state === 'failed');
  return (
    <span className="sa-pill">
      {busy > 0 ? <>
        <span className="sa-pilldot" style={{ background: subagentTint('running') }} />
        <span>{busy} working</span>
      </> : <>
        {failed ? <Bang size={9} color={subagentTint('failed')} />
          : <SF name="checkmark" size={9} weight={700} color={subagentTint('done')} />}
        <span>{failed ? 'Finished with errors' : 'Done'}</span>
      </>}
    </span>
  );
}

// ── Tree ──

/** Per level, what its trunk goes on to past row `i`: the state of the next
 *  row on that level, or nothing once the level ends. */
export function trunksAt(rows: { agent: Subagent; depth: number }[], i: number): (SubagentState | null)[] {
  const row = rows[i];
  const out: (SubagentState | null)[] = [];
  for (let d = 0; d <= row.depth; d++) {
    const next = rows.slice(i + 1).find(r => r.depth <= d);
    out.push(next && next.depth === d ? next.agent.state : null);
  }
  return out;
}

function Tree({ shown, offset, opened, onOpen }: {
  shown: Subagent[]; offset: number; opened: ReadonlySet<string>; onOpen: (id: string) => void;
}) {
  const rows = subagentTree(shown);
  return (
    <div className="sa-tree">
      <div className="sa-treein">
        {rows.length > 1 && (
          <div className="sa-split">
            <SplitGlyph size={11} color="var(--label-secondary)" />
            <span>Split into {rows.length} tasks</span>
          </div>
        )}
        {rows.map((row, i) => {
          const trunks = trunksAt(rows, i);
          return (
            <div key={row.agent.id} className="sa-rowwrap" style={{ paddingLeft: row.depth * INDENT }}>
              {trunks.slice(0, row.depth).map((s, d) => s &&
                <span key={d} className="sa-trunk" style={{ left: d * INDENT + 6, background: trunkInk(s) }} />)}
              <SubagentRow agent={row.agent} single={rows.length === 1} next={trunks[row.depth]} offset={offset}
                           open={opened.has(row.agent.id)} onToggle={() => onOpen(row.agent.id)} />
            </div>
          );
        })}
      </div>
    </div>
  );
}

const trunkInk = (s: SubagentState) => `color-mix(in srgb, ${subagentTint(s)} 45%, transparent)`;

/** BranchLine: down the left, a rounded turn at `bend`, out to the right. */
function branchPath(w: number, h: number, bend: number, r: number, last: boolean, x = 0.75): string {
  return `M${x} 0 L${x} ${bend - r} Q${x} ${bend} ${x + r} ${bend} L${w} ${bend}` + (last ? '' : ` M${x} ${bend - r} L${x} ${h}`);
}

function SubagentRow({ agent, single, next, offset, open, onToggle }: {
  agent: Subagent; single: boolean; next: SubagentState | null; offset: number; open: boolean; onToggle: () => void;
}) {
  const busy = agent.state === 'running';
  const tint = subagentTint(agent.state);
  const steps = open ? agent.steps : busy ? agent.steps.slice(-3) : [];
  const now = useMachineNow(offset, busy);
  return (
    <div className="sa-row">
      {!single && (
        <span className="sa-branch" aria-hidden>
          {next && <span className="sa-trunk own" style={{ background: trunkInk(next) }} />}
          <svg width={15} height={LINE} className="sa-branchsvg">
            <path d={branchPath(14.75, LINE, LINE / 2, 7, true)} fill="none" stroke={tint} strokeOpacity={busy ? 0.75 : 0.6}
                  strokeWidth={1.5} strokeLinecap="round" />
          </svg>
        </span>
      )}
      <div className="sa-rowbody">
        <button type="button" className="sa-title" onClick={onToggle} title={agent.model || undefined} aria-expanded={open}>
          <Mark state={agent.state} />
          <span className="sa-name">{agent.title || 'Subagent'}</span>
          {agent.kind && agent.kind !== agent.title && <span className="sa-kind">{agent.kind}</span>}
          <span className="sa-spacer" />
          <span className="sa-time">{duration(elapsed(agent, now))}</span>
          <span className={cx('sa-chev', open && 'open')}><SF name="chevron.right" size={9} weight={600} /></span>
        </button>
        <div className="sa-steps">
          {steps.map((s, n) => (
            <StepRow key={n} step={s} live={busy && n === steps.length - 1} tint={tint}
                     last={n === steps.length - 1 && !(busy && !agent.steps.length)} />
          ))}
          {busy && !agent.steps.length && <StepRow step={null} live tint={tint} last />}
          {!busy && <Outcome agent={agent} open={open} tint={tint} />}
        </div>
      </div>
    </div>
  );
}

/** What it came back with: one line, or all of it. */
function Outcome({ agent, open, tint }: { agent: Subagent; open: boolean; tint: string }) {
  if (open && agent.state === 'done' && agent.text) {
    return <div className="sa-prose"><Markdown text={agent.text} /></div>;
  }
  return <div className={cx('sa-outcome', open && 'open')} style={{ color: tint }}>{outcome(agent)}</div>;
}

/** A ring that turns while it works; a mark once it's over. */
function Mark({ state }: { state: SubagentState }) {
  if (state === 'running') {
    const tint = subagentTint('running');
    return (
      <span className="sa-mark" role="img" aria-label={stateName(state)}>
        <svg width={14} height={14} viewBox="0 0 14 14" className="sa-ring">
          <circle cx={7} cy={7} r={5.5} fill="none" stroke={tint} strokeOpacity={0.2} strokeWidth={1.75} />
          {/* trim(0…0.3) of the circle, round caps */}
          <circle cx={7} cy={7} r={5.5} fill="none" stroke={tint} strokeWidth={1.75} strokeLinecap="round"
                  strokeDasharray={`${0.3 * 2 * Math.PI * 5.5} 100`} transform="rotate(0 7 7)" />
        </svg>
      </span>
    );
  }
  const symbol = state === 'done' ? 'checkmark' : 'minus';
  return (
    <span className="sa-mark sa-markdisk" role="img" aria-label={stateName(state)} style={{ background: subagentTint(state) }}>
      {state === 'failed' ? <Bang size={8} color="#fff" /> : <SF name={symbol} size={8} weight={800} color="#fff" />}
    </span>
  );
}

function StepRow({ step, live, tint, last }: { step: SubagentStep | null; live: boolean; tint: string; last: boolean }) {
  const ink = step?.failed ? subagentTint('failed') : undefined;
  return (
    <div className="sa-step">
      <svg width={11} height={STEP_LINE} className="sa-stepline" aria-hidden>
        <path d={branchPath(11, STEP_LINE, STEP_LINE / 2, 5, last, 0.625)} fill="none" stroke={tint} strokeOpacity={0.35}
              strokeWidth={1.25} strokeLinecap="round" />
      </svg>
      {step ? <>
        <span className="sa-stepicon" style={{ color: ink ?? (live ? tint : undefined) }}>
          <SF name={step.failed ? 'exclamationmark.triangle' : CATEGORY_SYMBOL[stepCategory(step.tool)]} size={10} />
        </span>
        {live
          ? <Glimmer text={doing(step)} />
          : <span className="sa-words" style={ink ? { color: ink } : undefined}>{did(step)}</span>}
      </> : (
        <span className="sa-glimmer sa-starting" role="img" aria-label="Starting…"><span className="sa-bar" /><span className="sa-bar sa-shine" aria-hidden /></span>
      )}
    </div>
  );
}

/** Light passing over what's under way. */
function Glimmer({ text }: { text: string }) {
  return (
    <span className="sa-glimmer sa-words">
      <span className="sa-dim">{text}</span>
      <span className="sa-shine" aria-hidden>{text}</span>
    </span>
  );
}

// ── Totals ──

function Totals({ shown, offset }: { shown: Subagent[]; offset: number }) {
  const running = shown.some(a => a.state === 'running');
  const now = useMachineNow(offset, running);
  const starts = shown.map(a => a.start).filter((t): t is number => t != null);
  const ends = shown.map(a => a.end).filter((t): t is number => t != null);
  const first = starts.length ? Math.min(...starts) : undefined;
  const last = running ? now : ends.length ? Math.max(...ends) : now;
  const tokens = shown.reduce((n, a) => n + a.tokens, 0);
  return (
    <div className="sa-totals">
      <Figure name="Elapsed" value={duration(first != null ? (last - first) / 1000 : 0)} />
      <Figure name="Steps" value={shown.reduce((n, a) => n + a.calls, 0).toLocaleString('en-US')} />
      {tokens > 0 && <Figure name="Tokens" value={compact(tokens)} />}
    </div>
  );
}

/** `.number.notation(.compactName)`: 143K, 1.2M. */
export function compact(n: number): string {
  return new Intl.NumberFormat('en-US', { notation: 'compact' }).format(n);
}

function Figure({ name, value }: { name: string; value: string }) {
  return <span className="sa-figure"><span className="sa-fname">{name}</span><span className="sa-fvalue">{value}</span></span>;
}
