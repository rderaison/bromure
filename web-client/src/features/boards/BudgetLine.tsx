// TaskBudgetLine (CodingKanbanView.swift): a task's budget on its card — a
// 3 px bar (none when spending can't be counted), what was spent, a warning
// for tokens without a price, and, once it's used up, Add / Stop.

import React from 'react';
import { Button } from '../../ui/kit';
import {
  type TaskBudget, BUDGET_HELP, budgetText, budgetTint, dollarText, fraction, raised, step, unpricedText,
} from './budget';

export function BudgetLine({ budget: b, onRaise, onStop }: {
  budget: TaskBudget; onRaise?: (dollars: number) => void; onStop?: () => void;
}) {
  const warn = unpricedText(b);
  return (
    <div className="bd-budget" title={BUDGET_HELP} data-stopped={b.stopped || undefined}>
      {!b.uncounted && (
        <div className="bd-budget-bar" aria-hidden>
          <div style={{ width: `max(3px, ${(fraction(b) * 100).toFixed(2)}%)`, background: budgetTint(b) }} />
        </div>
      )}
      <div className="bd-budget-text l2">{budgetText(b)}</div>
      {warn && <div className="bd-budget-warn l3">{warn}</div>}
      {b.stopped && (onRaise || onStop) && (
        <div className="bd-hrow" style={{ gap: 6 }}>
          {onRaise && <Button size="small" onClick={e => { e.stopPropagation(); onRaise(raised(b)); }}>Add {dollarText(step(b))}</Button>}
          {onStop && <Button size="small" onClick={e => { e.stopPropagation(); onStop(); }}>Stop</Button>}
        </div>
      )}
    </div>
  );
}
