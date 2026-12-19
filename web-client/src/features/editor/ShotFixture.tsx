// Screenshot fixture (dev / scripts/shot.mjs only): the configuration editor
// on static demo data, with no server — the counterpart of the Mac's
// `bromure-ac __shot-ui browser-settings | browser-off | editor-new` renders,
// for side-by-side comparison. Mounted by main.tsx for `?shot=editor`:
//
//   ?shot=editor&scene=browser-settings|browser-off|editor-new|prefs|workspace[&cat=<category>][&w=880&h=872]
//
// Nothing here talks to a host: every request is answered from the fixture.

import React, { useSyncExternalStore } from 'react';
import { MenuHost } from '../../ui/kit';
import { appearance } from '../../app/appearance';
import type { RemoteHost } from '../../core/remote/host';
import { EditorWindow, type EditorTarget } from './EditorWindow';
import { resolveCategory, TEMPLATE_ID, type Doc } from './model';

const WS_ID = '7B1D3C2E-5A44-4E59-9C1A-2F0C6D8E9A01';

function profileFor(scene: string): Doc {
  const p: Doc = { id: WS_ID, name: 'Claude Dev', tool: 'claude', authMode: 'subscription', homeModel: 'ext4' };
  if (scene === 'browser-settings' || scene === 'browser-off') p.strictSandbox = true;
  if (scene === 'browser-off') p.browserDisabled = true;
  if (scene === 'ship-legacy') { p.claudeShipDisabled = true; p.claudeShipLegacyOff = true; }
  if (scene === 'certs') p.guardrails = { trustedCertificates: [
    { id: 'C1', host: 'git.internal.example.com', sha256: 'AB:12:CD:34:EF:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF:12:34:56:78:90:AB:CD:EF:12:34:56:78:90' },
    { id: 'C2', host: 'registry.internal', sha256: 'deadbeef' },
  ] };
  return p;
}

function fakeHost(scene: string): RemoteHost {
  const isNew = scene === 'editor-new';
  const workspaces = [{ id: isNew ? 'W1' : WS_ID, name: isNew ? 'Workspace 1' : 'Claude Dev', state: 'stopped' }];
  // A host's template is a Profile() saved once: Profile.init's defaults (trace level, cursor,
  // opacity), which differ from the decoder's for a key that's absent.
  const template: Doc = { id: TEMPLATE_ID, name: 'Defaults', tool: 'claude', authMode: 'subscription', memoryGB: 8, homeModel: 'ext4',
    traceLevel: 'aiDetails', cursorShape: 'block', windowOpacity: 0.97 };
  const answer = (method: string, path: string): any => {
    if (path === '/models/settings') return {};
    if (path === '/preferences') return template;
    if (path === '/storage/defaults') return { homeImageGB: 8 };
    if (path.endsWith('?storage=1')) return {
      baseBytes: 6.1e9, baseVersion: '512', hasDisk: true, diskBytes: 1.3e9, hasHome: true, homeBytes: 2.4e9,
      homeCapacity: 32 * 2 ** 30, homeIsImage: true, isRunning: false, defaultHomeGB: 16,
    };
    if (path.startsWith('/profiles/')) return profileFor(scene);
    return method === 'GET' ? {} : { ok: true };
  };
  const host = {
    target: { name: 'Mac Studio', id: 'shot' },
    // One installed local model, as on the Mac the reference shots come from
    // (Fusion's local leg and judge pickers read it).
    state: { workspaces, agentSessions: [],
      localModels: { unifiedMemGB: 64, models: { 'mlx-community/Qwen3-8B-4bit-DWQ': { installed: true } } } },
    status: 'connected',
    onState: () => () => {},
    onChange: () => () => {},
    request: async (method: string, path: string) => answer(method, path),
    send: () => {},
    refreshSoon: () => {},
  };
  return host as unknown as RemoteHost;
}

export function ShotFixture() {
  useSyncExternalStore(appearance.subscribe, appearance.effective);
  const q = new URLSearchParams(location.search);
  const scene = q.get('scene') ?? 'workspace';
  const host = React.useMemo(() => fakeHost(scene), [scene]);
  const def = scene.startsWith('browser') ? 'browser' : undefined;
  const target: EditorTarget = scene === 'editor-new'
    ? { mode: 'new', category: resolveCategory(q.get('cat')) }
    : scene === 'prefs'
      ? { mode: 'preferences', category: resolveCategory(q.get('cat')) }
      : { mode: 'workspace', workspaceID: WS_ID, category: resolveCategory(q.get('cat') ?? def) };
  return (
    <MenuHost>
      <div className={'ed-shot' + (q.get('inactive') === '1' ? ' inactive' : '')} style={{ zIndex: 0 }}>
        <EditorWindow host={host} target={target} close={() => {}} frameless />
      </div>
    </MenuHost>
  );
}
