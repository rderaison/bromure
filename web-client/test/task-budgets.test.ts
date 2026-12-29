import { describe, it, expect, vi } from 'vitest';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  budgetOf, fraction, isNearlyUsed, step, raised, dollarText, shortCount, budgetText, unpricedText, budgetTint,
  budgetStopped, hostBudgets, budgetChoices, draftDollars, budgetSave,
} from '../src/features/boards/budget';
import { BudgetLine } from '../src/features/boards/BudgetLine';
import { setBudget } from '../src/features/boards/checkActions';
import { needsAttention, rebaseDraft, type CodingTask } from '../src/features/boards/model';

// Task budgets, as TaskBudget.swift and TaskBudgetLine (CodingKanbanView.swift)
// in 81c2dd9e8 / a10b8af4a have them.

const spend = (output: number, dollars: number, unpricedTokens = 0) =>
  ({ usage: { input: 0, output, cacheRead: 0, cacheWrite: 0, cacheWriteLong: 0 }, dollars, unpricedTokens });
const task = (over: Partial<CodingTask> = {}): CodingTask => ({
  id: 'T1', title: 'Add CSV export', details: '', stage: 'inProgress', profileID: 'W1', repoPath: '~', tool: 'claude',
  comments: [], createdAt: '2026-12-28T00:00:00Z', ...over,
} as CodingTask);
const withBudget = (b: any, over: Partial<CodingTask> = {}) => task({ budget: { conversations: [], ...b }, ...over });
const B = (b: any) => budgetOf(withBudget(b))!;

describe('reading a budget', () => {
  it('takes the host’s figures, tolerating what’s missing', () => {
    expect(B({ dollars: 5, spend: spend(62_000, 1.24) })).toEqual({ dollars: 5, spent: 1.24, tokens: 62_000, unpricedTokens: 0, stopped: false, uncounted: false, free: false });
    expect(B({ dollars: 5 })).toEqual({ dollars: 5, spent: 0, tokens: 0, unpricedTokens: 0, stopped: false, uncounted: false, free: false });
    expect(B({ dollars: 5, spend: { usage: { input: 10, cacheRead: 20, cacheWrite: 30, output: 40, cacheWriteLong: 30 } } }).tokens).toBe(100);
    expect(B({ dollars: 5, stoppedAt: '2026-12-28T01:00:00Z', uncounted: true })).toMatchObject({ stopped: true, uncounted: true });
    expect(B({ dollars: 5, uncounted: 'yes', spend: { dollars: -1 } })).toMatchObject({ uncounted: false, spent: 0 });
  });
  it('no budget, or not one', () => {
    expect(budgetOf(task())).toBeNull();
    expect(budgetOf(withBudget({ dollars: 0 }))).toBeNull();
    expect(budgetOf(withBudget({ dollars: '5' }))).toBeNull();
    expect(budgetOf(task({ budget: 5 }))).toBeNull();
  });
});

describe('the figures', () => {
  it('fraction, the warning at 80 %, the step and what Add sets', () => {
    expect(fraction(B({ dollars: 5, spend: spend(0, 1.24) }))).toBeCloseTo(0.248);
    expect(fraction(B({ dollars: 5, spend: spend(0, 9) }))).toBe(1);
    expect(isNearlyUsed(B({ dollars: 5, spend: spend(0, 3.99) }))).toBe(false);
    expect(isNearlyUsed(B({ dollars: 5, spend: spend(0, 4) }))).toBe(true);
    expect(step(B({ dollars: 5 }))).toBe(5);
    expect(step(B({ dollars: 15 }))).toBe(10);
    expect(step(B({ dollars: 100 }))).toBe(50);
    expect(step(B({ dollars: 0.5 }))).toBe(0.5);
    expect(raised(B({ dollars: 5, spend: spend(0, 5.06) }))).toBeCloseTo(10.06);
    expect(raised(B({ dollars: 5, spend: spend(0, 2) }))).toBe(10);
  });
  it('ModelSpend’s dollars and short counts', () => {
    expect(dollarText(1.239)).toBe('$1.24');
    expect(dollarText(0)).toBe('$0.00');
    expect(dollarText(0.004)).toBe('<$0.01');
    expect(shortCount(950)).toBe('950');
    expect(shortCount(62_400)).toBe('62k');
    expect(shortCount(62_600)).toBe('63k');
    expect(shortCount(999_499)).toBe('999k');
    expect(shortCount(999_500)).toBe('1.0M');
    expect(shortCount(1_250_000)).toBe('1.3M');
  });
  it('says it as the Mac does', () => {
    expect(budgetText(B({ dollars: 5, spend: spend(62_000, 1.24) }))).toBe('$1.24 of $5.00 (62k tokens)');
    expect(budgetText(B({ dollars: 2, uncounted: true }))).toBe("Spending can't be counted here, so the budget won't stop it");
    expect(unpricedText(B({ dollars: 2, spend: spend(480_000, 0, 480_000) }))).toBe("480k tokens have no known price and don't count toward the budget");
    expect(unpricedText(B({ dollars: 2, spend: spend(480_000, 0, 480_000), uncounted: true }))).toBeNull();
    expect(unpricedText(B({ dollars: 2, spend: spend(1, 1) }))).toBeNull();
  });
  it('the bar: accent, orange from 80 %, red when stopped; an uncounted one never warns', () => {
    expect(budgetTint(B({ dollars: 5, spend: spend(0, 1) }))).toBe('var(--accent)');
    expect(budgetTint(B({ dollars: 5, spend: spend(0, 4.32) }))).toBe('var(--orange)');
    expect(budgetTint(B({ dollars: 5, spend: spend(0, 5.06), stoppedAt: 'x' }))).toBe('var(--red)');
    expect(budgetTint(B({ dollars: 5, spend: spend(0, 4.5), uncounted: true }))).toBe('var(--accent)');
  });
});

describe('the card line', () => {
  const html = (b: any, raise?: (d: number) => void, stop?: () => void) =>
    renderToStaticMarkup(React.createElement(BudgetLine, { budget: B(b), onRaise: raise, onStop: stop }));
  it('a bar, the text, and the unpriced warning', () => {
    const h = html({ dollars: 2, spend: spend(480_000, 0, 480_000) });
    expect(h).toContain('bd-budget-bar');
    expect(h).toContain('max(3px, 0.00%)');
    expect(h).toContain('$0.00 of $2.00 (480k tokens)');
    expect(h).toContain('bd-budget-warn');
  });
  it('no bar when it can’t be counted', () => {
    const h = html({ dollars: 2, uncounted: true });
    expect(h).not.toContain('bd-budget-bar');
    expect(h).toContain('budget won&#x27;t stop it');
  });
  it('Add and Stop only once used up, and only where they can be done', () => {
    const f = () => {};
    expect(html({ dollars: 5, spend: spend(0, 4) }, f, f)).not.toContain('Stop');
    const stopped = { dollars: 5, spend: spend(0, 5.06), stoppedAt: 'x' };
    expect(html(stopped, f, f)).toContain('Add $5.00');
    expect(html(stopped, f, f)).toContain('Stop');
    expect(html(stopped)).not.toContain('Add $5.00');   // Review: bar and text only
    expect(html(stopped, undefined, f)).not.toContain('Add $');
  });
  it('Add raises past what was spent; Stop stops', () => {
    const raise = vi.fn(), stop = vi.fn();
    const buttons: any[] = [];
    const walk = (n: any) => { if (!n || typeof n !== 'object') return; if (Array.isArray(n)) { n.forEach(walk); return; }
      if (n.props?.onClick && n.props?.size === 'small') buttons.push(n); walk(n.props?.children); };
    walk((BudgetLine as any)({ budget: B({ dollars: 5, spend: spend(0, 5.06), stoppedAt: 'x' }), onRaise: raise, onStop: stop }));
    const ev = { stopPropagation: vi.fn() };
    buttons[0].props.onClick(ev); buttons[1].props.onClick(ev);
    expect(raise.mock.calls[0][0]).toBeCloseTo(10.06);
    expect(stop).toHaveBeenCalled();
    expect(ev.stopPropagation).toHaveBeenCalledTimes(2);
  });
});

describe('the board', () => {
  it('a used-up task In Progress needs the user', () => {
    const st: any = { workspaces: [], vms: [], agentSessions: [] };
    expect(budgetStopped(withBudget({ dollars: 5, stoppedAt: 'x' }))).toBe(true);
    expect(budgetStopped(withBudget({ dollars: 5, stoppedAt: 'x' }, { stage: 'testing' }))).toBe(false);
    expect(budgetStopped(withBudget({ dollars: 5 }))).toBe(false);
    expect(needsAttention(withBudget({ dollars: 5, stoppedAt: 'x' }), st)).toBe(true);
    expect(needsAttention(withBudget({ dollars: 5 }), st)).toBe(false);
  });
  it('POST /tasks/<id>/budget: the limit, {} for none, a refusal said', async () => {
    const host: any = { request: vi.fn(async () => ({ ok: true })), refreshSoon: vi.fn() }, say = vi.fn();
    expect(await setBudget(host, 'T/1', 10.06, say)).toBe(true);
    expect(host.request).toHaveBeenCalledWith('POST', '/tasks/T%2F1/budget', { dollars: 10.06 }, { allowError: true });
    await setBudget(host, 'T1', undefined, say);
    expect(host.request).toHaveBeenLastCalledWith('POST', '/tasks/T1/budget', {}, { allowError: true });
    expect(Object.keys(host.request.mock.calls[1][2])).toEqual([]);
    expect(say).not.toHaveBeenCalled();
    expect(host.refreshSoon).toHaveBeenCalledTimes(2);
    host.request = vi.fn(async () => ({ ok: false, error: 'Not a budget' }));
    expect(await setBudget(host, 'T1', 5, say)).toBe(false);
    expect(say).toHaveBeenCalledWith(expect.objectContaining({ message: 'Not a budget' }));
    host.request = vi.fn(async () => ({ error: 'unknown action', action: 'budget' }));
    expect(await setBudget(host, 'T1', 5, say)).toBe(false);
    expect(say).toHaveBeenLastCalledWith(expect.objectContaining({ message: 'unknown action' }));
    host.request = vi.fn(async () => { throw new Error('connection lost'); });
    expect(await setBudget(host, 'T1', 5, say)).toBe(false);
    expect(say).toHaveBeenLastCalledWith(expect.objectContaining({ message: 'connection lost' }));
  });
  it('only a host that says so has budgets', () => {
    expect(hostBudgets({ taskBudgets: true })).toBe(true);
    expect(hostBudgets({ taskBudgets: 'yes' })).toBe(false);
    expect(hostBudgets({ tasks: { tasks: [withBudget({ dollars: 5 })] } })).toBe(false);
    expect(hostBudgets(undefined)).toBe(false);
  });
});

describe('the editor', () => {
  it('offers the presets and the task’s own limit', () => {
    expect(budgetChoices()).toEqual([1, 2, 5, 10, 20, 50]);
    expect(budgetChoices(7.5)).toEqual([1, 2, 5, 7.5, 10, 20, 50]);
    expect(budgetChoices(5)).toEqual([1, 2, 5, 10, 20, 50]);
  });
  it('reads a draft’s limit within the host’s range', () => {
    expect(draftDollars(withBudget({ dollars: 5 }))).toBe(5);
    expect(draftDollars(task())).toBeUndefined();
    expect(draftDollars(withBudget({ dollars: 0.001 }))).toBeUndefined();
    expect(draftDollars(withBudget({ dollars: 20_000 }))).toBeUndefined();
  });
  const opened = withBudget({ dollars: 5, spend: spend(100, 1) });
  it('an existing task’s save never carries a budget: another client’s stays', () => {
    const s = budgetSave(opened, opened, false, true);
    expect('budget' in s.doc).toBe(false);
    expect(s.set).toBeNull();
    // Opened without one, set elsewhere meanwhile: still not sent, nor cleared.
    const s2 = budgetSave(task(), task(), false, true);
    expect('budget' in s2.doc).toBe(false);
    expect(s2.set).toBeNull();
  });
  it('the user’s change goes to the budget route', () => {
    expect(budgetSave({ ...opened, budget: { ...(opened.budget as any), dollars: 20 } }, opened, false, true).set).toEqual({ dollars: 20 });
    expect(JSON.stringify(budgetSave({ ...opened, budget: undefined }, opened, false, true).set)).toBe('{}');
    expect('dollars' in budgetSave({ ...opened, budget: undefined }, opened, false, true).set!).toBe(false);
    expect(budgetSave(withBudget({ dollars: 2 }), task(), false, true).set).toEqual({ dollars: 2 });
  });
  it('a new task carries its limit, only the limit', () => {
    const s = budgetSave(withBudget({ dollars: 2, spend: spend(5, 5), stoppedAt: 'x' }), task(), true, true);
    expect(s.doc.budget).toEqual({ dollars: 2 });
    expect(s.set).toBeNull();
    expect('budget' in budgetSave(task(), task(), true, true).doc).toBe(false);
  });
  it('a host without budgets never gets the field', () => {
    expect('budget' in budgetSave(withBudget({ dollars: 2 }), task(), true, false).doc).toBe(false);
    const s = budgetSave(withBudget({ dollars: 2 }), task(), false, false);
    expect('budget' in s.doc).toBe(false);
    expect(s.set).toBeNull();
  });
  it('the user’s choice is carried over when the card moved on while the sheet was open', () => {
    const was = task({ stage: 'backlog' }), now = withBudget({ dollars: 9 }, { stage: 'inProgress', branchSlug: 'r2' });
    const draft = { ...was, budget: { dollars: 2 } };
    expect((rebaseDraft(draft, was, now).budget as any).dollars).toBe(2);
    expect((rebaseDraft(was, was, now).budget as any).dollars).toBe(9);
  });
});
