// DEV / SHOT ONLY: the subagents panel over SubagentsPreview's fixture
// (SubagentsPanel.swift), `?shot=subagents`, `subagents-done`, `subagents-one`.
//
//   node scripts/shot.mjs out.png --dist .build-x --query 'shot=subagents' --w 760 --h 448 --delay 1200

import React, { useMemo } from 'react';
import { SubagentsPanel } from './SubagentsPanel';
import { SubagentsModel, newSubagent, type Subagent, type SubagentState, type SubagentStep } from './subagents';

export function subagentsFixture(which: string, now: number): Subagent[] {
  const agent = (id: string, title: string, kind: string, state: SubagentState, ago: number, o: {
    took?: number; tokens: number; steps: SubagentStep[]; text?: string; error?: string; parent?: string;
  }): Subagent => {
    const a = newSubagent(id, title);
    a.kind = kind; a.state = state; a.start = now - ago * 1000; a.parent = o.parent ?? '';
    if (state !== 'running') a.end = a.start + (o.took ?? 0) * 1000;
    a.tokens = o.tokens; a.calls = o.steps.length * 3; a.steps = o.steps; a.text = o.text ?? ''; a.error = o.error ?? '';
    return a;
  };
  const step = (tool: string, detail: string, f: { worded?: boolean; running?: boolean; failed?: boolean } = {}): SubagentStep =>
    ({ tool, detail, worded: !!f.worded, running: !!f.running, failed: !!f.failed });
  const done = which.endsWith('done');
  const list = [
    agent('a', 'Map the checkout flow', 'Explore', 'done', 96, {
      took: 41, tokens: 48_200, steps: [step('Grep', 'applyDiscount'), step('Read', 'src/checkout/total.ts')],
      text: 'The discount is applied twice: once in `total.ts`, once in the API route.' }),
    agent('b', 'Fix the double discount', 'general-purpose', done ? 'done' : 'running', 96, {
      took: 88, tokens: 71_900,
      steps: [step('Read', 'src/checkout/total.ts'), step('Edit', 'src/checkout/total.ts'),
              step('Bash', 'Run the checkout tests', { worded: true, running: !done })],
      text: 'Fixed in `total.ts`; all **64 checkout tests** pass.' }),
    agent('c', 'Check the order emails', '', done ? 'done' : 'running', 52, {
      took: 60, tokens: 22_400,
      steps: [step('web_fetch', 'docs.example.com/receipts', { failed: true }),
              step('read_file', 'emails/receipt.tsx', { running: !done })],
      text: 'Receipts show the right total once the fix is in.', parent: 'b' }),
    agent('d', 'Update the changelog', 'worker', done ? 'failed' : 'running', 4, {
      took: 3, tokens: 900, steps: [], error: 'API error: overloaded, gave up after 10 tries' }),
  ];
  return which.endsWith('-one') ? [list[1]] : list;
}

export function SubagentsShot({ which }: { which: string }) {
  const now = useMemo(() => Date.now(), []);
  const model = useMemo(() => { const m = new SubagentsModel(); m.show(subagentsFixture(which, now)); return m; }, [which, now]);
  return (
    <div style={{ position: 'fixed', inset: 0, display: 'flex', flexDirection: 'column', justifyContent: 'flex-end', background: 'var(--text-bg)' }}>
      <SubagentsPanel model={model} since={now - 200_000} />
      <div style={{ height: 60, margin: 14, borderRadius: 14, boxShadow: 'inset 0 0 0 1px var(--ac-hairline)' }} />
    </div>
  );
}
