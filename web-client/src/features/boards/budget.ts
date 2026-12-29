// Task budgets (TaskBudget.swift, TaskBudgetLine in CodingKanbanView.swift):
// what a task may spend, in dollars at the models' list prices. The host
// counts and stops; the client shows the figures and sets the limit.
//
// Wire: CodingTask.budget {dollars, spend {usage {input, output, cacheRead,
// cacheWrite, …}, dollars, unpricedTokens}, conversations, stoppedAt?,
// uncounted?}. /state `taskBudgets: true`: the host has budgets (no flag: no
// menu, never the field). POST /tasks/<id>/budget {dollars: n} or {} for no
// limit; raising a stopped task resumes its agent. POST /tasks for an
// existing task without `budget` keeps the one it has: only a new task
// carries `budget: {dollars}` in its first save.

import type { CodingTask } from './model';

export interface TaskBudget {
  dollars: number;
  spent: number;
  tokens: number;
  unpricedTokens: number;
  stopped: boolean;
  uncounted: boolean;
  /** Its model costs nothing: nothing to hold it to. */
  free: boolean;
}

export const PRESETS = [1, 2, 5, 10, 20, 50] as const;
const MIN = 0.01, MAX = 10_000;
const WARN_AT = 0.8;

const num = (v: unknown) => typeof v === 'number' && isFinite(v) ? v : 0;

/** The task's budget as this client reads it; null: none (or not one). */
export function budgetOf(t: CodingTask): TaskBudget | null {
  const b = t.budget as any;
  if (!b || !(num(b.dollars) > 0)) return null;
  const spend = b.spend && typeof b.spend === 'object' ? b.spend : {};
  const u = spend.usage && typeof spend.usage === 'object' ? spend.usage : {};
  return {
    dollars: b.dollars, spent: Math.max(0, num(spend.dollars)),
    tokens: num(u.input) + num(u.cacheRead) + num(u.cacheWrite) + num(u.output),
    unpricedTokens: num(spend.unpricedTokens),
    stopped: b.stoppedAt != null, uncounted: b.uncounted === true, free: b.free === true,
  };
}

export const fraction = (b: TaskBudget) => b.dollars > 0 ? Math.min(1, Math.max(0, b.spent / b.dollars)) : 1;
export const isNearlyUsed = (b: TaskBudget) => fraction(b) >= WARN_AT;
/** What "Add" adds: the largest preset not above the limit, else the limit. */
export const step = (b: TaskBudget) => [...PRESETS].reverse().find(p => p <= b.dollars) ?? b.dollars;
/** One more of the same, past what was spent, whatever that was. */
export const raised = (b: TaskBudget) => Math.max(b.dollars, b.spent) + step(b);

/** ModelSpend.dollarText. */
export const dollarText = (d: number) => d > 0 && d < 0.01 ? '<$0.01' : `$${d.toFixed(2)}`;
/** ModelSpend.short: 950, 62k, 1.2M. */
export function shortCount(n: number) {
  if (n < 1000) return String(n);
  if (n < 999_500) return `${Math.round(n / 1000)}k`;
  return `${(n / 1_000_000).toFixed(1)}M`;
}

/** TaskBudget.text. */
export const budgetText = (b: TaskBudget) => b.uncounted
  ? "Spending can't be counted here, so the budget won't stop it"
  : `${dollarText(b.spent)} of ${dollarText(b.dollars)} (${shortCount(b.tokens)} tokens)`;
/** TaskBudget.unpricedText. */
export const unpricedText = (b: TaskBudget) => !b.uncounted && !b.free && b.unpricedTokens > 0
  ? `${shortCount(b.unpricedTokens)} tokens have no known price and don't count toward the budget` : null;

/** The bar's colour: red once used up, orange from 80 %, else the accent. */
export const budgetTint = (b: TaskBudget) => b.stopped ? 'var(--red)' : !b.uncounted && isNearlyUsed(b) ? 'var(--orange)' : 'var(--accent)';

/** Used up while In Progress: waiting for the user (TaskLiveState.needsAttention). */
export const budgetStopped = (t: CodingTask) => t.stage === 'inProgress' && budgetOf(t)?.stopped === true;

/** Whether the host has budgets (/state `taskBudgets: true`). */
export const hostBudgets = (st: unknown) => (st as any)?.taskBudgets === true;

/** The editor's menu: the presets, and the task's own limit when it's another. */
export const budgetChoices = (own?: number) =>
  [...new Set<number>([...PRESETS, ...(own && own > 0 ? [own] : [])])].sort((a, b) => a - b);

/** The limit a draft holds; undefined: no limit. */
export const draftDollars = (t: CodingTask): number | undefined => {
  const d = (t.budget as any)?.dollars;
  return typeof d === 'number' && d >= MIN && d <= MAX ? d : undefined;
};

/** What an editor save sends: the task document, and the budget to set
 *  apart (null: leave it). An existing task's document never carries a
 *  budget (the host keeps the one it has, another client's included); the
 *  user's change goes to the budget route. A new task carries its limit,
 *  only the limit. A host without budgets gets neither. */
export function budgetSave(draft: CodingTask, base: CodingTask, isNew: boolean, hasBudgets: boolean):
  { doc: CodingTask; set: { dollars?: number } | null } {
  const { budget: _b, ...doc } = draft;
  void _b;
  if (!hasBudgets) return { doc: doc as CodingTask, set: null };
  const want = draftDollars(draft);
  if (isNew) return { doc: (want == null ? doc : { ...doc, budget: { dollars: want } }) as CodingTask, set: null };
  if (want === draftDollars(base)) return { doc: doc as CodingTask, set: null };
  return { doc: doc as CodingTask, set: want == null ? {} : { dollars: want } };
}

export const BUDGET_HELP = "Counted at the models' list prices. On a subscription this isn't a bill: it's a yardstick.";
export const BUDGET_EDITOR_HELP = "When the task has used this much, its agent stops and the card asks you. Counted at the models' list prices, also on a subscription.";
