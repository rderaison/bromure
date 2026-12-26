// DEV / SHOT ONLY: the Files pane of a VM that's off (Memory saver), over a
// fixture host: its disk listed and README.md previewed, as FileExplorerViews'
// picture. `?shot=files-off`, `?shot=files-off-unsettled`, `?shot=files-off-suspended`.
//
//   node scripts/shot.mjs out.png --dist .build-x --query 'shot=files-off' --w 300 --h 420 --delay 1500

import React, { useEffect } from 'react';
import { HostCtxProvider, useHostCtx } from '../../app/hostContext';
import { FilePane } from './FilePane';

const README = '# Clock\n\nA small clock.\n\n- shows the time\n- rings at noon\n';
const b64 = (s: string) => btoa(unescape(encodeURIComponent(s)));

function fixtureHost(unsettled: boolean, state: 'off' | 'suspended'): any {
  const entries: Record<string, { name: string; dir: boolean }[]> = {
    '/home/ubuntu': [
      { name: 'docs', dir: true }, { name: 'src', dir: true }, { name: '.git', dir: true },
      { name: 'build.sh', dir: false }, { name: 'Package.swift', dir: false }, { name: 'README.md', dir: false },
    ],
  };
  return {
    target: { id: 'shot-files', name: 'Shot' },
    status: 'connected',
    state: { workspaces: [{ id: 'W', name: 'Clock', state }], vms: [{ id: 'W', state, tabs: [{ index: 1, active: true, cwd: '/home/ubuntu' }] }], agentSessions: [] },
    onChange: () => () => {}, onState: () => () => {},
    guestExec: () => Promise.reject(new Error('VM not running: Clock')),
    guestFileOp: async (_w: string, op: any) => op.op === 'list'
      ? { offline: true, unsettled, entries: entries[op.path] ?? [] }
      : { offline: true, data: b64(README) },
  };
}

function Open() {
  const { setFilePaneOpen, select, filePaneOpen } = useHostCtx();
  useEffect(() => { select({ kind: 'workspace', workspaceID: 'W', windowIndex: 1 } as any); setFilePaneOpen(true); }, []);
  useEffect(() => {
    if (!filePaneOpen) return;
    const t = setTimeout(() => (window as any).__bromure?.files?.select('README.md'), 300);
    return () => clearTimeout(t);
  }, [filePaneOpen]);
  return null;
}

export function FilesShot({ which }: { which: string }) {
  const host = React.useMemo(() => fixtureHost(which === 'files-off-unsettled', which === 'files-off-suspended' ? 'suspended' : 'off'), [which]);
  return (
    <HostCtxProvider host={host}>
      <Open />
      <div style={{ position: 'fixed', inset: 0, display: 'flex', justifyContent: 'flex-end', background: 'var(--window-bg)' }}><FilePane /></div>
    </HostCtxProvider>
  );
}
