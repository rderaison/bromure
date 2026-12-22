// AgentUpdateView.swift: the server's agent update, chosen and started here
// and run there. Opening asks what could be updated (AgentUpdatePicker); the
// update then shows how it goes. Closing the sheet leaves it running.

import React, { useCallback, useEffect, useRef, useState } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { Button, Spinner } from '../../ui/kit';
import { keyOwnedByControl } from '../../ui/keys';
import { AgentAvatar } from '../sidebar/AgentAvatar';
import { agentKind } from '../newsession/agents';
import {
  agentStatus, allOn, available, chosenRows, failureNote, isOn, loadSkipped, parseUpdate, pickTools, powerNote,
  retryBody, rowFailed, rowOver, rowStatus, saveSkipped, setAll, startBody, toggleRow, toggleTool, unsettled,
  type Skipped, type UpdateRow, type UpdateState,
} from './agentUpdate';

const MANUAL_WHY = 'These agents don’t say when they’re idle on this machine, so they keep their old version until you restart them.';
const LEAD = 'Running agents restart with their conversation as soon as they’re idle.';

export function AgentUpdateSheet({ host, onClose }: { host: RemoteHost; onClose: () => void }) {
  const [state, setState] = useState<UpdateState | null>(null);
  /** What could be updated, while the user chooses (null: not choosing). */
  const [plan, setPlan] = useState<UpdateRow[] | null>(null);
  const [skipped, setSkipped] = useState<Skipped>(() => loadSkipped(host.target.id));
  const [note, setNote] = useState<string | null>(null);
  // Commands sent: a status asked for before the last one says nothing of it.
  const generation = useRef(0);
  const latest = useRef<UpdateState | null>(null);
  /** The agents the update was started with (Try Again keeps them). */
  const tools = useRef<string[] | null>(null);
  const name = host.target.name;

  const ask = useCallback(async (body: Record<string, unknown>) => {
    if (body.action !== 'status') generation.current++;
    const mine = generation.current;
    const into: { status?: number } = {};
    let json: any = null;
    try { json = await host.request('POST', '/agent-update', body, { allowError: true, statusInto: into }); } catch { /* unanswered */ }
    if (mine !== generation.current) return;
    const s = into.status === 200 ? parseUpdate(json) : null;
    if (s?.plan) { setPlan(s.rows); setNote(null); return; }
    if (s) { latest.current = s; setState(s); setPlan(null); setNote(null); return; }
    setNote(failureNote(name, into.status, body.action, json?.error, !!latest.current?.running));
    if (into.status !== undefined && latest.current) { latest.current = { ...latest.current, running: false }; setState(latest.current); }
  }, [host, name]);

  useEffect(() => {
    let live = true, timer: ReturnType<typeof setTimeout>;
    const tick = async () => {
      if (unsettled(latest.current)) await ask({ action: 'status' });
      if (live) timer = setTimeout(tick, 2000);
    };
    // The plan, or (an update already under way there) its live state.
    void ask({ action: 'plan' }).then(() => { if (live) timer = setTimeout(tick, 2000); });
    return () => { live = false; generation.current++; clearTimeout(timer); };
  }, [ask]);

  const choose = (next: Skipped) => { setSkipped(next); saveSkipped(host.target.id, next); };
  const update = () => {
    const body = plan && startBody(plan, skipped);
    if (!body) return;
    tools.current = body.tools;
    setPlan(null);
    void ask(body);
  };
  const retry = (failed: string[]) => {
    if (!failed.length) setNote(null);
    void ask(retryBody(failed, tools.current, state?.rows ?? []));
  };

  if (plan) return <Picker name={name} rows={plan} skipped={skipped} choose={choose} update={update} close={onClose} />;

  const rows = state?.rows ?? [];
  const over = rows.filter(rowOver).length;
  const failed = rows.filter(rowFailed).map(r => r.id);
  return (
    <div className="mc-sheet au-sheet" style={{ maxHeight: '80vh' }}>
      <Header name={name} />
      {!state && !note
        ? <div style={{ minHeight: 80, display: 'grid', placeItems: 'center' }}><Spinner /></div>
        : <div className="au-progress" role="progressbar" aria-valuemin={0} aria-valuemax={rows.length} aria-valuenow={over}>
            <div className="au-progress-track"><div className="au-progress-fill" style={{ width: `${100 * over / Math.max(rows.length, 1)}%` }} /></div>
          </div>}
      {note && <div role="alert" className="au-note">{note}</div>}
      <div className="mc-scroll mc-col" style={{ gap: 8, padding: '14px 24px' }}>
        {rows.map(r => (
          <div key={r.id} className="au-panel mc-col" style={{ gap: 8, padding: 12, flexShrink: 0 }}>
            <div className="mc-row" style={{ gap: 8 }}>
              <span className="au-dot" style={{ background: r.color || 'var(--gray)' }} />
              <span className="mc-ellipsis" style={{ fontSize: 13, fontWeight: 600 }}>{r.name}</span>
              <span className="mc-spacer" />
              <span className="mc-secondary" title={r.manual ? MANUAL_WHY : undefined}
                    style={{ fontSize: 11.5, color: r.phase === 'failed' ? 'var(--red)' : undefined }}>{rowStatus(r)}</span>
              {(r.phase === 'starting' || r.phase === 'updating') && <Spinner size={11} />}
            </div>
            {r.agents.map(a => (
              <div key={a.tool} className="mc-row" style={{ gap: 8, fontSize: 12 }}>
                <AgentAvatar tool={a.tool} size={18} />
                <span>{agentKind(a.tool).displayName}</span>
                <span className="mc-spacer" />
                <span className="mc-num mc-ellipsis" title={a.why}
                      style={{ fontSize: 11.5, color: a.phase === 'failed' ? 'var(--red)' : a.phase === 'done' && a.before !== a.after ? 'var(--label)' : 'var(--label-secondary)' }}>{agentStatus(a)}</span>
              </div>
            ))}
          </div>
        ))}
      </div>
      <div className="au-bar">
        <span className="mc-secondary mc-num" style={{ fontSize: 12 }}>{state ? `${over} of ${rows.length} workspaces` : ''}</span>
        <span className="mc-spacer" />
        {state?.running
          ? <Button size="large" disabled={state.cancelled} title="Finish the agent being installed, then stop." onClick={() => void ask({ action: 'stop' })}>Stop</Button>
          : (failed.length > 0 || note) && <Button size="large" onClick={() => retry(failed)}>Try Again</Button>}
        <Button size="large" variant="prominent" onClick={onClose}>{state?.running ? 'Hide' : 'Done'}</Button>
      </div>
    </div>
  );
}

function Header({ name }: { name: string }) {
  return (
    <div className="au-head">
      <div className="mc-row" style={{ gap: 8, alignItems: 'baseline' }}>
        <span className="au-title">Update Agents</span>
        <span className="mc-secondary mc-ellipsis" style={{ fontSize: 13 }}>{name}</span>
      </div>
      <div className="mc-secondary" style={{ fontSize: 12, lineHeight: '15px' }}>{LEAD}</div>
    </div>
  );
}

/** checkmark.circle.fill / circle, 15 pt. */
function Check({ on }: { on: boolean }) {
  return on
    ? <svg className="au-check" width="16" height="16" viewBox="0 0 16 16" aria-hidden><circle cx="8" cy="8" r="7.5" fill="var(--accent)" /><path d="M4.8 8.3l2.1 2.1 4.3-4.6" fill="none" stroke="#fff" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
    : <svg className="au-check" width="16" height="16" viewBox="0 0 16 16" aria-hidden><circle cx="8" cy="8" r="7" fill="none" stroke="color-mix(in srgb, var(--label-secondary) 60%, transparent)" strokeWidth="1.2" /></svg>;
}

/** AgentUpdatePicker: which agents, and which workspaces. */
function Picker({ name, rows, skipped, choose, update, close }: {
  name: string; rows: UpdateRow[]; skipped: Skipped; choose: (s: Skipped) => void; update: () => void; close: () => void;
}) {
  const ids = chosenRows(rows, skipped);
  const all = allOn(rows, skipped);
  const any = rows.some(r => available(r, skipped));
  return (
    <div className="mc-sheet au-sheet" style={{ maxHeight: '80vh' }}
         onKeyDown={e => {
           // Return is Update, the default button; a focused button keeps its own.
           if (e.key === 'Enter' && !keyOwnedByControl(e, e.currentTarget) && ids.length) { e.preventDefault(); update(); }
         }}>
      <Header name={name} />
      <div className="mc-scroll mc-col" style={{ gap: 8, padding: '0 24px 14px' }}>
        <div className="au-section">Agents</div>
        <div className="au-tools">
          {pickTools(rows).map(t => {
            const on = !skipped.tools.includes(t);
            return (
              <button key={t} className="au-panel au-tool" aria-pressed={on} onClick={() => choose(toggleTool(skipped, t))}>
                <AgentAvatar tool={t} size={18} />
                <span className="mc-ellipsis au-tool-name">{agentKind(t).displayName}</span>
                <span className="mc-spacer" />
                <Check on={on} />
              </button>
            );
          })}
        </div>
        <div className="mc-row" style={{ paddingTop: 10 }}>
          <span className="au-section">Workspaces</span>
          <span className="mc-spacer" />
          <button className="au-link" disabled={!any} onClick={() => choose(setAll(rows, skipped, !all))}>{all ? 'Deselect All' : 'Select All'}</button>
        </div>
        {rows.map(r => {
          const on = isOn(r, skipped), can = available(r, skipped), why = powerNote(r);
          return (
            <button key={r.id} className="au-panel au-row" aria-pressed={on} disabled={!can} onClick={() => choose(toggleRow(skipped, r.id))}>
              <Check on={on} />
              <span className="au-dot" style={{ background: r.color || 'var(--gray)' }} />
              <span className="mc-col" style={{ gap: 2, minWidth: 0, alignItems: 'flex-start' }}>
                <span className="mc-ellipsis" style={{ fontSize: 13, fontWeight: 600, maxWidth: '100%' }}>{r.name}</span>
                {why && <span className="mc-secondary" style={{ fontSize: 11 }}>{why}</span>}
              </span>
              <span className="mc-spacer" style={{ minWidth: 8 }} />
              <span className="mc-row" style={{ gap: 4 }}>
                {r.agents.map(a => (
                  <span key={a.tool} title={agentKind(a.tool).displayName} style={{ opacity: on && !skipped.tools.includes(a.tool) ? 1 : 0.3, display: 'inline-flex' }}>
                    <AgentAvatar tool={a.tool} size={18} />
                  </span>
                ))}
              </span>
            </button>
          );
        })}
      </div>
      <div className="au-bar">
        <span className="mc-secondary mc-num" style={{ fontSize: 12 }}>{`${ids.length} of ${rows.length} workspaces`}</span>
        <span className="mc-spacer" />
        <Button size="large" onClick={close}>Cancel</Button>
        <Button size="large" variant="prominent" disabled={!ids.length} onClick={update}>Update</Button>
      </div>
    </div>
  );
}
