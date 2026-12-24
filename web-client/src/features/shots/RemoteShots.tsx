// Screenshot fixtures (`?shot=<name>`, scripts/shot.mjs) for the remote-window
// sheets that need no server: static data only, nothing is sent anywhere.
//   guest-link       "Open a Page from the Workspace?" (GuestLinks.tsx)
//   signin-progress  "Signing in to …" (ModelsShared.SignInProgressSheet)
//   host-folders     "Choose a folder on …" (HostFolderPicker, 520×460 under a
//                    28 pt title bar, as __shot-ui host-folders)
//   agent-update-pick / agent-update  Update Agents: the choice, then the
//                    progress (AgentUpdatePreview’s rows, 560×600 under a 28 pt title bar, as the window)
//   base-image       the newer-base notice and its chooser (BaseImageUpdates.tsx)

import React from 'react';
import { GuestLinkSheet } from '../guestlinks/GuestLinks';
import { SignInProgressSheet } from '../editor/categories/ModelsShared';
import { AgentUpdateSheet } from '../machines/AgentUpdateSheet';
import { HostFolderPicker } from '../editor/folders/HostFolderPicker';

/** A host that answers POST /agent-update with `json`, and nothing else. */
function updateHost(json: unknown): any {
  return { target: { id: 'shot-update', name: 'This Mac' },
           request: async (_m: string, _p: string, _b: unknown, o?: { statusInto?: { status?: number } }) => { if (o?.statusInto) o.statusInto.status = 200; return json; } };
}
const row = (id: string, name: string, color: string, tools: string[], power = 'on', extra: Record<string, unknown> = {}) =>
  ({ id, name, color, phase: 'queued', power, agents: tools.map(tool => ({ tool, phase: 'waiting' })), restarted: 0, pending: 0, manual: 0, ...extra });
import { BaseImageChooser, NoticeBar } from '../machines/BaseImageUpdates';
import { parseBaseDoc, undecided } from '../machines/baseImage';
import type { RemoteHost } from '../../core/remote/host';

const BASE_DOC = parseBaseDoc({ current: '201.1', workspaces: [
  { id: 'a1', name: 'Payments API', base: '201', state: 'older', onOlderBase: true },
  { id: 'b2', name: 'Web Frontend', base: '201', state: 'older', onOlderBase: true },
  { id: 'c3', name: 'Data Pipeline', base: null, state: 'unknown', onOlderBase: true },
] })!;
const baseHost = { state: { workspaces: [{ id: 'a1', name: 'Payments API', state: 'running' }] }, onState: () => () => {},
                   request: async () => ({}) } as unknown as RemoteHost;

export function shotFixtureName(): string | null {
  try { return new URLSearchParams(location.search).get('shot'); } catch { return null; }
}

export function RemoteShots({ name }: { name: string }) {
  const none = () => {};
  switch (name) {
    case 'guest-link':
      return <GuestLinkSheet link={{ id: 'shot', url: 'https://example.com/docs/getting-started?ref=workspace', workspace: 'Payments API' }} onAnswer={none} />;
    case 'signin-progress':
      return <SignInProgressSheet name="Nous Portal" hostName="build-server" onHide={none} />;
    case 'host-folders': {
      const home = '/home/sonya';
      const initial = { path: home, home, confined: true, truncated: false,
        folders: ['Documents', 'Projects', 'dotfiles', 'infra', 'notes'].map(name => ({ name, path: home + '/' + name })) };
      return (
        <div style={{ position: 'fixed', inset: 0, zIndex: 9000, background: 'var(--hf-window)' }}>
          <div style={{ marginTop: 28 }}>
            <HostFolderPicker bare hostName="Build server" initial={initial} list={() => Promise.reject({ kind: 'noAnswer' })} onPick={none} onCancel={none} />
          </div>
        </div>
      );
    }
    case 'agent-update-pick': {
      localStorage.setItem('agentUpdate.skipped.shot-update', JSON.stringify({ tools: ['kimi'], workspaces: ['payments'] }));
      const plan = { running: false, cancelled: false, plan: true, rows: [
        row('platform', 'Platform', '#3B82F6', ['claude', 'codex']), row('payments', 'Payments', '#10B981', ['claude']),
        row('research', 'Research', '#F59E0B', ['claude', 'kimi'], 'suspended'), row('website', 'Website', '#EC4899', ['codex']),
        row('studio', 'studio-native', '#5E8BDE', ['claude']), row('office', 'office-pc', '#8B5CF6', ['claude', 'codex'], 'offline')] };
      return <div className="au-shot" style={{ position: 'fixed', inset: 0, zIndex: 9000, background: 'var(--ac-canvas)' }}><div style={{ width: 560, height: 600, marginTop: 28, display: 'grid' }}><AgentUpdateSheet host={updateHost(plan)} onClose={none} /></div></div>;
    }
    case 'agent-update': {
      const done = (tool: string, before: string, after: string) => ({ tool, phase: 'done', before, after });
      const live = { running: true, cancelled: false, rows: [
        { ...row('platform', 'Platform', '#3B82F6', []), phase: 'finished', restarted: 3, agents: [done('claude', '2.1.340', '2.1.353'), done('codex', '0.98.0', '0.98.0')] },
        { ...row('payments', 'Payments', '#10B981', []), phase: 'restarting', restarted: 1, pending: 2, agents: [done('claude', '2.1.340', '2.1.353')] },
        { ...row('research', 'Research', '#F59E0B', []), phase: 'updating', agents: [{ tool: 'claude', phase: 'updating' }, { tool: 'kimi', phase: 'waiting' }] },
        row('website', 'Website', '#EC4899', []),
        { ...row('studio', 'studio-native', '#5E8BDE', []), phase: 'finished', restarted: 1, manual: 1, agents: [done('claude', '2.1.340', '2.1.353')] }] };
      return <div className="au-shot" style={{ position: 'fixed', inset: 0, zIndex: 9000, background: 'var(--ac-canvas)' }}><div style={{ width: 560, height: 600, marginTop: 32, display: 'grid' }}><AgentUpdateSheet host={updateHost(live)} onClose={none} /></div></div>;
    }
    case 'base-image':
      return (
        <div style={{ position: 'fixed', inset: 0, background: 'var(--ac-canvas)' }}>
          <NoticeBar current="201.1" count={3} onLater={none} onChoose={none} />
          <BaseImageChooser host={baseHost} current="201.1" rows={undecided(BASE_DOC)} onDone={none} />
        </div>
      );
    default:
      return null;
  }
}
