// The decisions inbox in a host window: one model per mirrored host
// (startInbox: attached once, refreshed every second so the sidebar badge
// stays live while another surface is on stage), the window's home when the
// server has workspaces, and the stage surface itself.

import React, { useEffect, useRef } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { useHostCtx } from '../../app/hostContext';
import { useRemote } from '../../app/store';
import { RemoteInboxHost } from './host';
import { DecisionInboxModel, type InboxStore } from './model';
import { DecisionInboxView, InboxNavRow } from './InboxView';

/** UserDefaults' stand-in: a per-user UI pref (what was put away / seen), per server. */
function localStore(hostID: string): InboxStore {
  const k = (key: string) => `bromure.inbox.${hostID}.${key}`;
  return {
    get(key) { try { const v = JSON.parse(localStorage.getItem(k(key)) ?? '{}'); return v && typeof v === 'object' ? v : {}; } catch { return {}; } },
    set(key, v) { try { localStorage.setItem(k(key), JSON.stringify(v)); } catch {} },
  };
}

interface Entry { model: DecisionInboxModel; ui: { openChat(id: string): void; openTask(id: string): void }; users: number }
const models = new WeakMap<RemoteHost, Entry>();

function entry(host: RemoteHost): Entry {
  let e = models.get(host);
  if (!e) {
    const ui = { openChat: (_: string) => {}, openTask: (_: string) => {} };
    const model = new DecisionInboxModel(new RemoteInboxHost(host, { openChat: id => ui.openChat(id), openTask: id => ui.openTask(id) }), localStore(host.target.id));
    e = { model, ui, users: 0 };
    models.set(host, e);
  }
  return e;
}

export function inboxModel(host: RemoteHost): DecisionInboxModel { return entry(host).model; }

/** Whether this server keeps agent sessions (an older one gets no inbox). */
export function useHasInbox(host: RemoteHost): boolean {
  return useRemote(host, s => Array.isArray(s.agentSessions)) === true;
}

/** Mounted once per host window: runs the model and makes the inbox home. */
export function InboxBridge() {
  const { host, select, selection } = useHostCtx();
  const hasInbox = useHasInbox(host);
  const hasWorkspaces = useRemote(host, s => (s.workspaces?.length ?? 0) > 0) === true;
  const e = entry(host);
  // The chat a message came from (o, Open session): it leaves the inbox.
  e.ui.openChat = id => select({ kind: 'session', sessionID: id });
  e.ui.openTask = () => select({ kind: 'task-board' });
  useEffect(() => {
    if (!hasInbox) return;
    e.users++;
    e.model.start();
    return () => { if (--e.users === 0) e.model.stop(); };
  }, [hasInbox, e]);
  // Opening the window lands on the inbox once the server has a workspace
  // (selectInitialSession) — not later, so a tab that arrives late doesn't
  // take over the stage.
  const homed = useRef(false);
  useEffect(() => {
    if (homed.current || !hasInbox || !hasWorkspaces) return;
    homed.current = true;
    if (selection.kind !== 'inbox') { e.model.close(); select({ kind: 'inbox' }); }
  }, [hasInbox, hasWorkspaces]);   // eslint-disable-line react-hooks/exhaustive-deps
  return null;
}

/** The stage surface. */
export function InboxStage() {
  const { host } = useHostCtx();
  return <DecisionInboxView model={inboxModel(host)} />;
}

/** The sidebar's single "Inbox" row: always lands on For you, reader closed. */
export function SidebarInboxRow() {
  const { host, selection, select } = useHostCtx();
  const model = inboxModel(host);
  return (
    <div style={{ paddingBottom: 6 }}>
      <InboxNavRow model={model} selected={selection.kind === 'inbox'}
                   onShow={() => { model.setTab('needsYou'); select({ kind: 'inbox' }); }} />
    </div>
  );
}

export { DecisionInboxView, InboxNavRow };
