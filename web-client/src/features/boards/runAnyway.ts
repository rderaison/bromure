// "Run Anyway" on an automation run the prompt-injection screen blocked
// (server main dd32154f): Dismiss used to be the only way out of Needs
// Attention. The server waives the screen for that event once, for the very
// prompt it refused (an item edited since is screened again), and logs it to
// the Security Log. It's behind a confirmation naming what was flagged.

import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import type { Run } from './model';
import type { ConfirmSpec } from './kanban';

/** AutomationRunRecord.canRunAnyway: a blocked event's run, still in Needs
 *  Attention, not waived yet. A server without the feature never sends
 *  `screenedDigest`, so the button doesn't show against it. */
export function canRunAnyway(r: Run): boolean {
  return r.outcome === 'blocked' && !!r.itemKey && typeof r.screenedDigest === 'string'
    && !r.runAnywayAt && !r.acknowledgedAt;
}

export function runAnywayConfirmation(host: Pick<RemoteHost, 'send'>, r: Run): ConfirmSpec {
  return {
    title: 'Run this item anyway?',
    message: `The prompt-injection screen blocked it (${r.detail}). Its text comes from outside, and the agent would read it as its instructions. Run it only if you trust it. If the text changes before the run, it is screened again.`,
    buttons: [
      { label: 'Run Anyway', role: 'destructive', action: () => host.send('POST', `/automation-runs/${seg(r.id)}/run-anyway`) },
      { label: 'Cancel', role: 'cancel' },
    ],
  };
}

export const RUN_ANYWAY_HELP = 'Run the agent on this item without the prompt-injection screen';
