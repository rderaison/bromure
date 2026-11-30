import { describe, it, expect } from 'vitest';
import { canRunAnyway, runAnywayConfirmation } from '../src/features/boards/runAnyway';
import { classify, type Run } from '../src/features/boards/model';

// A run the prompt-injection screen blocked sat in Needs Attention with
// Dismiss as its only way out. The server (main dd32154f) can now run it
// anyway; the client offers that behind a confirmation, and only for runs
// the server says it can waive.

const blocked = (p: Partial<Run> = {}): Run => ({
  id: 'R1', automationID: 'A1', firedAt: '2026-11-29T10:00:00Z', outcome: 'blocked',
  detail: 'issue #12 — instruction override', itemKey: 'issue:12', screenedDigest: 'ab'.repeat(32), ...p,
});

describe('Run Anyway', () => {
  it('is offered on a blocked event still in Needs Attention', () => {
    const r = blocked();
    expect(canRunAnyway(r)).toBe(true);
    expect(classify([r], () => false).needsAttention).toEqual([r]);
  });

  it('is not offered once used or dismissed, for a failure, or by a server without the feature', () => {
    expect(canRunAnyway(blocked({ runAnywayAt: '2026-11-29T11:00:00Z', acknowledgedAt: '2026-11-29T11:00:00Z' }))).toBe(false);
    expect(canRunAnyway(blocked({ acknowledgedAt: '2026-11-29T11:00:00Z' }))).toBe(false);
    expect(canRunAnyway(blocked({ outcome: 'failed' }))).toBe(false);
    expect(canRunAnyway(blocked({ itemKey: undefined }))).toBe(false);
    expect(canRunAnyway(blocked({ screenedDigest: undefined }))).toBe(false);
  });

  it('asks first, naming what was flagged; only the confirm button sends it', () => {
    const sent: [string, string][] = [];
    const spec = runAnywayConfirmation({ send: (m: string, p: string) => { sent.push([m, p]); } } as any, blocked({ id: 'R 1/x' }));
    expect(spec.message).toContain('instruction override');
    expect(sent).toEqual([]);
    spec.buttons.find(b => b.role === 'cancel')!.action?.();
    expect(sent).toEqual([]);
    const go = spec.buttons.find(b => b.role === 'destructive')!;
    expect(go.label).toBe('Run Anyway');
    go.action!();
    expect(sent).toEqual([['POST', '/automation-runs/R%201%2Fx/run-anyway']]);
  });
});
