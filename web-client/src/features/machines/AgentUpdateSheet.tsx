// AgentUpdateView.swift: the server's agent update, started here and run
// there. Closing the sheet leaves it running.

import React, { useCallback, useEffect, useRef, useState } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { Button, Spinner } from '../../ui/kit';
import { AgentAvatar } from '../sidebar/AgentAvatar';
import { agentKind } from '../newsession/agents';
import { agentStatus, parseUpdate, rowFailed, rowOver, rowStatus, unsettled, type UpdateState } from './agentUpdate';

const MANUAL_WHY = 'These agents don’t say when they’re idle on this machine, so they keep their old version until you restart them.';

export function AgentUpdateSheet({ host, onClose }: { host: RemoteHost; onClose: () => void }) {
  const [state, setState] = useState<UpdateState | null>(null);
  const [note, setNote] = useState<string | null>(null);
  // Commands sent: a status asked for before the last one says nothing of it.
  const generation = useRef(0);
  const latest = useRef<UpdateState | null>(null);
  const name = host.target.name;

  const ask = useCallback(async (body: Record<string, unknown>) => {
    if (body.action !== 'status') generation.current++;
    const mine = generation.current;
    const into: { status?: number } = {};
    let json: any = null;
    try { json = await host.request('POST', '/agent-update', body, { allowError: true, statusInto: into }); } catch { /* unanswered */ }
    if (mine !== generation.current) return;
    const s = into.status === 200 ? parseUpdate(json) : null;
    if (s) { latest.current = s; setState(s); setNote(null); return; }
    if (into.status === undefined) {
      setNote(latest.current?.running ? `${name} isn’t answering. Its update carries on.` : `${name} didn’t answer. Try again in a moment.`);
      return;
    }
    if (latest.current) { latest.current = { ...latest.current, running: false }; setState(latest.current); }
    setNote(into.status === 404 ? `Update Bromure on ${name} first: it can’t update agents from here yet.` : json?.error ?? `${name} didn’t answer. Try again in a moment.`);
  }, [host, name]);

  useEffect(() => {
    let live = true, timer: ReturnType<typeof setTimeout>;
    const tick = async () => {
      if (unsettled(latest.current)) await ask({ action: 'status' });
      if (live) timer = setTimeout(tick, 2000);
    };
    void ask({ action: 'start' }).then(() => { if (live) timer = setTimeout(tick, 2000); });
    return () => { live = false; generation.current++; clearTimeout(timer); };
  }, [ask]);

  const rows = state?.rows ?? [];
  const over = rows.filter(rowOver).length;
  const failed = rows.filter(rowFailed).map(r => r.id);
  return (
    <div className="mc-sheet" style={{ maxHeight: '80vh' }}>
      <div className="mc-col" style={{ gap: 4, padding: '18px 20px 12px' }}>
        <div className="mc-row" style={{ gap: 8, alignItems: 'baseline' }}>
          <span className="mc-sheet-title">Update Agents</span>
          <span className="mc-secondary mc-ellipsis">{name}</span>
        </div>
        <div className="mc-secondary" style={{ fontSize: 12, lineHeight: '16px' }}>Every workspace gets the latest agents. Running ones restart with their conversation as soon as they’re idle.</div>
        {note && <div role="alert" style={{ fontSize: 12, color: 'var(--orange)' }}>{note}</div>}
      </div>
      <div className="mc-scroll mc-col" style={{ gap: 8, padding: '0 20px 14px' }}>
        {!state && !note && <div style={{ minHeight: 80, display: 'grid', placeItems: 'center' }}><Spinner /></div>}
        {rows.map(r => (
          <div key={r.id} className="mc-card mc-col" style={{ gap: 8, padding: 12, flexShrink: 0 }}>
            <div className="mc-row" style={{ gap: 8 }}>
              <span style={{ width: 8, height: 8, borderRadius: 4, background: r.color || 'var(--gray)', flexShrink: 0 }} />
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
      <div className="mc-sheet-bar">
        <span className="mc-secondary mc-num" style={{ fontSize: 12 }}>{state ? `${over} of ${rows.length} workspaces` : ''}</span>
        <span className="mc-spacer" />
        {state?.running
          ? <Button disabled={state.cancelled} title="Finish the agent being installed, then stop." onClick={() => void ask({ action: 'stop' })}>Stop</Button>
          : (failed.length > 0 || (!rows.length && note)) && <Button onClick={() => void ask(failed.length ? { action: 'start', workspaces: failed } : { action: 'start' })}>Try Again</Button>}
        <Button variant="prominent" onClick={onClose}>{state?.running ? 'Hide' : 'Done'}</Button>
      </div>
    </div>
  );
}
