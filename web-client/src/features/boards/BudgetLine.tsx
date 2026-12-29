// TaskBudgetLine (CodingKanbanView.swift): a task's budget on its card — a
// 3 px bar (none when spending can't be counted), what was spent, a warning
// for tokens without a price, and, once it's used up, Add / Stop.

import React from 'react';
import { Button } from '../../ui/kit';
import {
  type TaskBudget, BUDGET_HELP, budgetText, budgetTint, dollarText, fraction, raised, step, unpricedText,
} from './budget';
import type { Choice, TaskSize } from './sizes';
import type { Route } from './taskModel';

export function BudgetLine({ budget: b, onRaise, cheaper, freeModels, onFreeModel, onStop }: {
  budget: TaskBudget; onRaise?: (dollars: number, size?: TaskSize) => void;
  /** A size down it could go on with. */
  cheaper?: Choice | null;
  /** Models that cost nothing it could go on with. */
  freeModels?: Route[]; onFreeModel?: (anchor: DOMRect) => void; onStop?: () => void;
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
      {/* Its own row: a model's name doesn't fit beside the others. */}
      {b.stopped && onRaise && cheaper && (
        <div className="bd-hrow">
          <Button size="small" className="truncate" title="Go on with a smaller model, which costs less."
                  onClick={e => { e.stopPropagation(); onRaise(raised(b), cheaper.size); }}>Add {dollarText(step(b))} on {cheaper.model}</Button>
        </div>
      )}
      {b.stopped && onFreeModel && !!freeModels?.length && (
        <div className="bd-hrow">
          <Button size="small" className="truncate" title="Go on with a model of your own server or this machine, which costs nothing."
                  onClick={e => { e.stopPropagation(); onFreeModel((e.currentTarget as HTMLElement).getBoundingClientRect()); }}>
            {freeModels.length === 1 ? `Go on free on ${freeModels[0].model}` : 'Go On for Free…'}</Button>
        </div>
      )}
    </div>
  );
}
