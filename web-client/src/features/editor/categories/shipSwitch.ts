// Guardrails › "Allow /ship and /steward" (ProfileViews.swift, guardrails
// Protections): the switch and the re-enable answer, as edits of the draft.
// Profile encodes claudeShipLegacyOff only while it matters and decodes an
// absent one as claudeShipDisabled, so the draft states it explicitly
// whenever the switch moves (a partial save would otherwise read it back
// from claudeShipDisabled).

import type { Doc } from '../model';

const legacyOf = (d: Doc): boolean => (d.claudeShipLegacyOff as boolean | undefined) ?? !!d.claudeShipDisabled;

/** The switch: on = allowed. Turning it off drops a re-enable not applied yet. */
export function applyShipSwitch(d: Doc, on: boolean) {
  const legacy = legacyOf(d);
  d.claudeShipDisabled = !on;
  d.claudeShipLegacyOff = legacy;
  if (!on) delete d.claudeShipReclaimToken;
}

/** "Turn Them Back On": only while the switch is still on — the answer is
 *  for this re-enable. */
export function applyShipReclaim(d: Doc, token: string) {
  if (d.claudeShipDisabled) return;
  d.claudeShipReclaimToken = token;
  d.claudeShipLegacyOff = false;
}

export const newReclaimToken = () => crypto.randomUUID().toUpperCase();
