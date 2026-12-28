// TaskCheckLine (CodingKanbanView.swift): where a task's check stands, in a
// line, on its Review card and (`detailed`, with what the checker said) in
// its review.

import React from 'react';
import { SF } from '../../ui/icons';
import { cx } from '../../ui/kit';
import { MiniSpinner } from './kanban';
import { type TaskCheck, checkText } from './check';

export function CheckLine({ check, detailed }: { check: TaskCheck; detailed?: boolean }) {
  const icon = check.phase === 'running' ? <MiniSpinner size={detailed ? 11 : 10} />
    : check.phase === 'passed' ? <SF name="checkmark.seal.fill" size={detailed ? 12 : 11} color="var(--green)" />
    : check.phase === 'failed' ? <SF name="exclamationmark.triangle.fill" size={detailed ? 12 : 11} color="var(--orange)" />
    : <SF name="questionmark.circle" size={detailed ? 12 : 11} color="var(--label-secondary)" />;
  const summary = detailed && check.summary ? check.summary : '';
  return (
    <div className={cx('bd-checkline', detailed && 'detailed')} title={check.summary ?? ''} data-phase={check.phase}>
      <span className="bd-checkline-icon">{icon}</span>
      <span className="bd-checkline-text">
        <span className="bd-checkline-title truncate">{checkText(check)}</span>
        {summary && <span className="bd-checkline-summary l4 selectable">{summary}</span>}
      </span>
    </div>
  );
}
