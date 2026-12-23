// DEV / SHOT ONLY: Teleport's window over TeleportPreview's fixture,
// `?shot=teleport`, `?shot=teleport-servers` and `?shot=teleport-going`.
//
//   node scripts/shot.mjs out.png --dist .build-x --query 'shot=teleport' --w 540 --h 788 --delay 1200

import React, { useMemo } from 'react';
import { TeleportModel, type TeleportDestination, type TeleportMissing, type TeleportPlan } from './teleport';
import { TeleportView } from './TeleportWindow';

export function teleportFixture(): TeleportPlan {
  let n = 0;
  const d = (name: string, memoryGB: number, running: boolean, o: { busy?: number; open?: number; issue?: string; missing?: TeleportMissing[] } = {}): TeleportDestination =>
    ({ id: `00000000-0000-4000-8000-00000000000${++n}`.toUpperCase(), name, memoryGB, running, busy: o.busy ?? 0, open: o.open ?? 0,
       issue: o.issue, missing: o.missing ?? [] });
  return {
    from: 'API',
    options: [{ id: 'git:x', title: 'GitHub · octocat' }, { id: 'linear', title: 'Linear' }],
    required: ['git:x'], checked: true,
    destinations: [
      d('Staging', 16, true, { open: 2 }), d('GPU box', 32, false),
      d('Client work', 8, true, { busy: 1, missing: [{ id: 'git:x', title: 'GitHub · octocat', copies: true }] }),
      d('Playground', 8, false, { issue: 'Choose a model for Claude Code' }),
    ],
  };
}

export function TeleportShot({ which }: { which: string }) {
  const model = useMemo(() => {
    const m = new TeleportModel('Payment webhook retries', 'Claude Code', { request: () => new Promise(() => {}), open: () => {}, settings: () => {} });
    const plan = teleportFixture();
    const going = which === 'teleport-going';
    // TeleportPreview's other server: one ready, one with no credentials to copy.
    const server = { id: 'build', name: 'Build server', request: () => new Promise<null>(() => {}), open: () => {}, settings: () => {} };
    const away = which !== 'teleport-servers' ? [] : [{ server, destinations: [
      { id: '00000000-0000-4000-8000-0000000000B1', name: 'Nightly', memoryGB: 64, running: true, busy: 0, open: 0, missing: [] },
      { id: '00000000-0000-4000-8000-0000000000B2', name: 'Release', memoryGB: 16, running: false, busy: 0, open: 0,
        missing: [{ id: 'git:x', title: 'GitHub · octocat', copies: false, none: true }] },
    ] }];
    m.show(plan, plan.destinations[0].id, which === 'teleport' ? 'Finish the retry tests, then open a pull request.' : '',
      !going ? null : { run: '00000000-0000-4000-8000-0000000000AA', to: plan.destinations[0].id, phase: 'copying', percent: 62 }, away);
    return m;
  }, [which]);
  return <div style={{ position: 'fixed', left: 0, top: 0, bottom: 0, width: 540 }}><TeleportView model={model} close={() => {}} still /></div>;
}
