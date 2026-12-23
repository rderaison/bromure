// Teleport's window (TeleportView.swift): where the session goes, what it
// needs there, what the fresh agent is told; then the copy as it goes. It
// also offers the workspaces of the other servers this client has open.

import React, { useEffect, useRef, useSyncExternalStore } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import type { AgentSession } from '../../core/remote/types';
import type { StageSelection } from '../../app/hostContext';
import type { useWindows, WindowSpec } from '../../app/windows';
import { toolDisplayName } from '../stage/sessionState';
import { Button, Spinner, Switch, cx } from '../../ui/kit';
import { SF } from '../../ui/icons';
import { composing } from '../../ui/keys';
import { confirmAlert } from '../sidebar/Dialogs';
import { liveConnections } from '../../app/live';
import {
  TeleportModel, isReady, placeKey, teleportsAcross,
  type TeleportDestination, type TeleportFix, type TeleportMissing, type TeleportServer, type TeleportStatus,
} from './teleport';
import './teleport.css';

type WM = ReturnType<typeof useWindows>;

/** One window per session teleported. */
export function openTeleport(wm: WM, host: RemoteHost, select: (s: StageSelection) => void, s: AgentSession) {
  const id = 'teleport:' + s.id;
  // Open already: brought forward as it is (the same spec, the same model).
  const shown = specs.get(id);
  if (shown && wm.isOpen(id)) { wm.open(shown); return; }
  let close = () => {};
  const model = new TeleportModel(s.title, toolDisplayName(s.tool), {
    request: body => teleportRequest(host, s.id, body),
    open: session => {
      close();
      host.refreshSoon();
      select({ kind: 'session', sessionID: hostID(host.state?.agentSessions?.map(x => x.id), session) });
    },
    settings: (workspaceID, fix) => openSettings(host, workspaceID, fix),
    session: s.id,
    // Another server's `open` too is this window's end.
    others: () => otherServers(host).map(o => ({ ...o, open: (id: string) => { close(); o.open(id); } })),
  });
  const spec: WindowSpec = {
    id, title: 'Teleport · ' + s.title, width: 540, height: 640, minWidth: 460, minHeight: 460, chrome: 'none',
    render: ctx => { close = ctx.close; return <TeleportView model={model} close={ctx.close} />; },
  };
  specs.set(id, spec);
  wm.open(spec);
}
const specs = new Map<string, WindowSpec>();

/** One call to the host, as RemoteHostController.sessionRequest: a refusal
 *  (`{error}`, HTTP 400) is an answer, its sentence shown; only a call that
 *  got nothing back is "no answer" (null). A block of a repository (1 MiB)
 *  gets the time it takes, as the Mac's bulk lane. */
export async function teleportRequest(host: Pick<RemoteHost, 'request'>, sessionID: string, body: Record<string, unknown>): Promise<Record<string, unknown> | null> {
  try {
    const bulk = body.op === 'block' || body.op === 'put';
    const r = await host.request('POST', `/agent-sessions/${seg(sessionID)}/teleport`, body,
                                 { allowError: true, ...(bulk ? { timeoutMs: 90_000 } : {}) });
    return r && typeof r === 'object' && !Array.isArray(r) ? r as Record<string, unknown> : {};
  } catch { return null; }
}

function openSettings(host: RemoteHost, workspaceID: string, fix: TeleportFix) {
  window.dispatchEvent(new CustomEvent('bromure:open', {
    detail: { what: 'settings', workspaceID: hostID(host.state?.workspaces?.map(w => w.id), workspaceID),
              category: fix === 'models' ? 'localModels' : 'credentials' },
  }));
}

/** Where a host's window is (App.tsx's routes). */
export function hostRoute(host: Pick<RemoteHost, 'target'>): string {
  const t = host.target as RemoteHost['target'] & { peerDeviceID?: string };
  return t.peerDeviceID ? `#/peer/${encodeURIComponent(t.peerDeviceID)}` : `#/host/${encodeURIComponent(t.id)}`;
}

/** The other servers open in this client that take a session from another
 *  (`teleportAcross`), as places to go. Showing one of their sessions or
 *  settings brings their window here. */
export function otherServers(host: RemoteHost, all: RemoteHost[] = liveConnections()): TeleportServer[] {
  return all.filter(h => h !== host && h.target.id !== host.target.id && h.status === 'connected' && teleportsAcross(h.state))
    .map(h => ({
      id: h.target.id,
      name: h.target.name,
      request: (run, body) => teleportRequest(h, run, body),
      open: session => {
        h.refreshSoon();
        // Its window opens on the session (hostContext's kept selection).
        const id = hostID(h.state?.agentSessions?.map(x => x.id), session);
        try { localStorage.setItem(`bromure.sel.${h.target.id}`, JSON.stringify({ kind: 'session', sessionID: id })); } catch {}
        location.hash = hostRoute(h);
      },
      settings: (workspaceID, fix) => {
        location.hash = hostRoute(h);
        // Once its window is there: the settings event goes to it.
        setTimeout(() => openSettings(h, workspaceID, fix), 400);
      },
    }));
}

/** An id as the host's /state spells it: the wire's UUIDs are read in upper
 *  case (uuidString), a host may list them either way. */
export function hostID(known: string[] | undefined, id: string): string {
  return known?.find(k => k.toLowerCase() === id.toLowerCase()) ?? id;
}

let asking = 0;
/** The two confirmations, as the Mac's alerts. */
async function ask(title: string, message: string, ok: string): Promise<boolean> {
  asking++;
  try { return await confirmAlert(title, message, ok); } finally { asking--; }
}

export function TeleportView({ model, close, still = false }: { model: TeleportModel; close: () => void; still?: boolean }) {
  const snap = useSyncExternalStore(model.subscribe, model.get);
  useEffect(() => (still ? undefined : model.follow()), [model, still]);
  const running = model.running;
  const destination = model.destination;
  const teleport = async () => {
    const d = model.destination;
    if (!d) return;
    const server = model.server;
    if (await ask(server ? `Teleport to “${d.name}” on “${server.name}”?` : `Teleport to “${d.name}”?`,
      'The branch, its whole history and every file Git doesn’t ignore are copied there, any secrets in them included.', 'Teleport')) {
      void model.start();
    }
  };
  const copy = async (c: TeleportMissing, d: TeleportDestination) => {
    if (await ask(`Copy the ${c.title} credentials to “${d.name}”?`,
      'Agents there will be able to use them. The copy keeps its approval settings, and stays even if you don’t teleport.', 'Copy')) {
      void model.copy(c, d);
    }
  };
  const onKey = (e: React.KeyboardEvent) => {
    if (asking) return;
    if (e.key === 'Escape') { e.preventDefault(); close(); }
    else if (e.key === 'Enter' && !composing(e) && !(e.target instanceof HTMLTextAreaElement) && !(e.target instanceof HTMLButtonElement)
             && !snap.status && model.destination) { e.preventDefault(); void teleport(); }
  };
  const to = snap.status ? model.goingTo : '';
  return (
    <div className="tp" onKeyDown={onKey} tabIndex={-1}>
      <div className="tp-drag" data-drag />
      <header className="tp-head">
        <span className="tp-icon"><SF name="arrow.right.to.line" size={17} weight={600} color="#fff" /></span>
        <span className="tp-headtext">
          <span className="tp-title">{model.title}</span>
          <span className="tp-sub">A fresh {model.agent} goes on in another workspace. This one stays as it is.</span>
        </span>
      </header>
      {snap.status ? (
        <div className="tp-going"><TeleportProgress status={snap.status} from={snap.plan?.from ?? ''} to={to} still={still} /></div>
      ) : (
        <div className="tp-scroll">
          <Destinations model={model} onCopy={copy} />
          {!!snap.plan?.options.length && (
            <section className="tp-section">
              <div className="tp-label">Credentials it needs</div>
              <div className="tp-card">
                {snap.plan.options.map((o, i) => (
                  <React.Fragment key={o.id}>
                    {i > 0 && <div className="tp-divider" />}
                    <label className="tp-need">
                      <span className="tp-needtitle">{o.title}</span>
                      <Switch checked={snap.required.has(o.id)} onChange={v => model.need(o.id, v)} />
                    </label>
                  </React.Fragment>
                ))}
              </div>
            </section>
          )}
          <section className="tp-section">
            <div className="tp-labelrow">
              <span className="tp-label">First message</span>
              <button type="button" className="tp-addctx" disabled={snap.reading} onClick={() => void model.addContext()}>
                <SF name="text.append" size={12} /> Add Recent Conversation
              </button>
            </div>
            <textarea className="tp-handoff" value={snap.handoff} placeholder="What should it do next?"
                      onChange={e => model.setHandoff(e.target.value)} />
          </section>
        </div>
      )}
      <footer className="tp-foot">
        {snap.note && <div className="tp-note"><SF name="exclamationmark.triangle.fill" size={12} color="var(--orange)" /><span>{snap.note}</span></div>}
        <div className="tp-buttons">
          {running && <span className="tp-goes">{model.crosses ? 'You can close this, but keep Bromure open.' : 'It goes on if you close this.'}</span>}
          <span className="tp-spacer" />
          <Button size="large" onClick={close}>{running ? 'Close' : 'Cancel'}</Button>
          {!snap.status && <Button size="large" variant="prominent" disabled={!destination} onClick={() => void teleport()}>Teleport…</Button>}
        </div>
      </footer>
    </div>
  );
}

function Destinations({ model, onCopy }: { model: TeleportModel; onCopy: (c: TeleportMissing, d: TeleportDestination) => void }) {
  const snap = useSyncExternalStore(model.subscribe, model.get);
  const plan = snap.plan;
  return (
    <section className="tp-section">
      <div className="tp-label">Where to</div>
      {plan ? <>
        {!plan.destinations.length && !snap.away.length && <div className="tp-empty">There’s no other workspace yet. Create one first.</div>}
        {plan.destinations.map(d => (
          <DestinationRow key={d.id} d={d} on={snap.picked === d.id && isReady(d)} best={model.best === d.id}
                          onPick={() => model.pick(d.id)} onFix={fix => model.settings(d.id, fix)} onCopy={c => onCopy(c, d)} />
        ))}
        {snap.away.filter(a => a.destinations.length).map(a => (
          <React.Fragment key={a.server.id}>
            <div className="tp-server"><SF name="server.rack" size={12} weight={600} /> {a.server.name}</div>
            {a.destinations.map(d => {
              const key = placeKey(a.server.id, d.id);
              return (
                <DestinationRow key={key} d={d} on={snap.picked === key && isReady(d)} best={false}
                                onPick={() => model.pick(key)} onFix={fix => a.server.settings(d.id, fix)} />
              );
            })}
          </React.Fragment>
        ))}
      </> : (
        <div className="tp-checking"><Spinner size={14} /> Checking the workspaces…</div>
      )}
    </section>
  );
}

export function facts(d: TeleportDestination): string {
  const out = [`${d.memoryGB} GB`, d.running ? 'Awake' : 'Will wake up'];
  if (d.busy > 0) out.push(`${d.busy} working`);
  else if (d.open > 0) out.push(`${d.open} open`);
  return out.join(' · ');
}

/** What a destination lacks: none there (copyable or not), or another one. */
export const missingText = (c: TeleportMissing) =>
  c.copies || c.none ? `No ${c.title} credentials` : `Different ${c.title} credentials`;

/** `onCopy`: none for another server's workspace (nothing is copied there). */
function DestinationRow({ d, on, best, onPick, onFix, onCopy }: {
  d: TeleportDestination; on: boolean; best: boolean; onPick: () => void; onFix: (f: TeleportFix) => void; onCopy?: (c: TeleportMissing) => void;
}) {
  const ready = isReady(d);
  return (
    <div className={cx('tp-row', on && 'on')}>
      <button type="button" className="tp-pick" disabled={!ready} onClick={onPick} aria-pressed={on}>
        <span className="tp-radio">{on ? <CheckFill /> : <span className="tp-ring" />}</span>
        <span className="tp-rowtext">
          <span className="tp-nameline">
            <span className="tp-name">{d.name}</span>
            {best && <span className="tp-best">Best fit</span>}
          </span>
          <span className="tp-facts">{facts(d)}</span>
        </span>
        <span className="tp-dot" style={{ background: d.running ? 'var(--green)' : undefined }} aria-hidden />
      </button>
      {d.issue != null && (
        <Fix icon="cpu" text={d.issue}><Button size="small" onClick={() => onFix('models')}>Models…</Button></Fix>
      )}
      {d.missing.map(c => (
        <Fix key={c.id} icon="key" text={missingText(c)}>
          {c.copies && onCopy && <Button size="small" onClick={() => onCopy(c)}>Copy…</Button>}
          <Button size="small" onClick={() => onFix('credentials')}>Settings…</Button>
        </Fix>
      ))}
    </div>
  );
}

/** checkmark.circle.fill in the accent (Lucide's fills take currentColor). */
function CheckFill() {
  return (
    <svg width={17} height={17} viewBox="0 0 17 17" aria-hidden>
      <circle cx={8.5} cy={8.5} r={8} fill="var(--accent)" />
      <path d="M5.2 8.7l2.2 2.2 4.4-4.8" fill="none" stroke="#fff" strokeWidth={1.6} strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

function Fix({ icon, text, children }: { icon: string; text: string; children: React.ReactNode }) {
  return (
    <div className="tp-fix">
      <span className="tp-fixicon"><SF name={icon} size={11} weight={500} color="var(--orange)" /></span>
      <span className="tp-fixtext">{text}</span>
      <span className="tp-spacer" />
      {children}
    </div>
  );
}

/** The two workspaces, and the repository on its way between them. */
export function TeleportProgress({ status, from, to, still }: { status: TeleportStatus; from: string; to: string; still?: boolean }) {
  const part = status.phase === 'waking' ? 0 : status.percent / 100;
  const words = status.phase === 'waking' ? 'Getting both workspaces ready…'
    : status.phase === 'copying' ? `Copying the repository · ${status.percent}%`
    : status.phase === 'done' ? 'Done' : '';
  const flow = useRef<HTMLSpanElement>(null);
  return (
    <div className="tp-progress" role="status" aria-label={words}>
      <div className="tp-lane">
        <Node name={from} lit />
        <div className="tp-track">
          <span className="tp-fill" style={{ width: `${Math.max(0, Math.min(1, part)) * 100}%` }} />
          {status.phase === 'waking' && !still && <span ref={flow} className="tp-flow" />}
        </div>
        <Node name={to} lit={status.phase === 'done'} />
      </div>
      <div className="tp-words">{words}</div>
    </div>
  );
}

function Node({ name, lit }: { name: string; lit: boolean }) {
  return (
    <div className="tp-node">
      <span className={cx('tp-box', lit && 'lit')}><SF name="shippingbox" size={20} weight={500} /></span>
      <span className="tp-nodename">{name}</span>
    </div>
  );
}
