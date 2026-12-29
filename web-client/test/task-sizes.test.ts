import { describe, it, expect, vi } from 'vitest';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  isModel, modelsOf, modelFor, sizeChoiceLabel, offersSize, cheaper, stronger, sizeSave, sizeOf, larger, smaller,
  templateModel, setTemplateModel,
} from '../src/features/boards/sizes';
import { budgetOf } from '../src/features/boards/budget';
import { BudgetLine } from '../src/features/boards/BudgetLine';
import { setBudget, setSize } from '../src/features/boards/checkActions';
import { rebaseDraft, type CodingTask } from '../src/features/boards/model';
import { withoutAppDefaults } from '../src/features/editor/model';

// Task sizes, as TaskSize.swift (TaskModels) and CodingKanbanView.swift in
// 283ceeaa4 / aea8caf56 have them.

const M = { claude: { small: 'haiku', medium: 'sonnet', large: 'opus' }, codex: { small: '', medium: 'gpt-5.2', large: '' } };
const task = (over: Partial<CodingTask> = {}): CodingTask => ({
  id: 'T1', title: 'Speed up the import', details: '', stage: 'testing', profileID: 'W1', repoPath: '~', tool: 'claude',
  comments: [], createdAt: '2026-12-28T00:00:00Z', ...over,
} as CodingTask);
const failed = (sentBack = 2) => ({ phase: 'failed', runID: 'r', checker: 'codex', startedAt: 'x', endedAt: 'y', sentBack });
const stoppedBudget = { dollars: 5, spend: { dollars: 5.06 }, conversations: [], stoppedAt: 'x' };

describe('which model a size means', () => {
  it('a model name, never an option, a pattern or two words', () => {
    for (const ok of ['haiku', 'claude-sonnet-4-5', 'gpt-5.2', 'openai/gpt-oss:20b', '9b']) expect(isModel(ok)).toBe(true);
    for (const no of ['', '-m', '--model=x', 'two words', 'a*', '.x', 'x;rm', 'é', 'a'.repeat(81), 5, undefined]) expect(isModel(no)).toBe(false);
    expect(isModel('a'.repeat(80))).toBe(true);
  });
  it('the workspace row says; without taskModels, an older host', () => {
    expect(modelsOf({ taskModels: M })).toBe(M);
    expect(modelsOf({})).toBeUndefined();
    expect(modelsOf({ taskModels: [] })).toBeUndefined();
    expect(modelsOf({ taskModels: 'x' })).toBeUndefined();
    expect(modelsOf(undefined)).toBeUndefined();
  });
  it('by agent and size; empty is the agent’s own', () => {
    expect(modelFor(M, 'claude', 'large')).toBe('opus');
    expect(modelFor(M, 'codex', 'small')).toBeUndefined();
    expect(modelFor(M, 'codex', 'medium')).toBe('gpt-5.2');
    expect(modelFor({ kimi: { small: 'k2' } }, 'kimi', 'small')).toBeUndefined();
    expect(modelFor({ claude: { small: '--yolo' } }, 'claude', 'small')).toBeUndefined();
  });
  it('labels as the Mac’s menu', () => {
    expect(sizeChoiceLabel(M, 'claude', 'small')).toBe('Small (haiku)');
    expect(sizeChoiceLabel(M, 'codex', 'large')).toBe('Large');
    expect(sizeChoiceLabel(M, 'codex', 'medium')).toBe('Medium (gpt-5.2)');
  });
  it('a menu for claude and codex tasks, on a host with sizes', () => {
    expect(offersSize(M, 'claude')).toBe(true);
    expect(offersSize(M, 'codex')).toBe(true);
    expect(offersSize(M, 'kimi')).toBe(false);
    expect(offersSize(undefined, 'claude')).toBe(false);
  });
  it('sizes in order', () => {
    expect([larger('small'), larger('medium'), larger('large')]).toEqual(['medium', 'large', undefined]);
    expect([smaller('large'), smaller('medium'), smaller('small')]).toEqual(['medium', 'small', undefined]);
    expect(sizeOf(task({ size: 'huge' }))).toBeUndefined();
    expect(sizeOf(task({ size: 'large' }))).toBe('large');
  });
});

describe('TaskModels.cheaper: out of budget', () => {
  const ip = (over: Partial<CodingTask> = {}) => task({ stage: 'inProgress', budget: stoppedBudget, ...over });
  it('from the agent’s own model: medium', () => {
    expect(cheaper(ip(), M)).toEqual({ size: 'medium', model: 'sonnet' });
  });
  it('a size down', () => {
    expect(cheaper(ip({ size: 'large' }), M)).toEqual({ size: 'medium', model: 'sonnet' });
    expect(cheaper(ip({ size: 'medium' }), M)).toEqual({ size: 'small', model: 'haiku' });
    expect(cheaper(ip({ size: 'small' }), M)).toBeNull();
  });
  it('only when it means another model', () => {
    expect(cheaper(ip({ launchedModel: 'sonnet' }), M)).toBeNull();
    expect(cheaper(ip({ tool: 'codex', size: 'medium' }), M)).toBeNull();   // codex small = its own
    expect(cheaper(ip({ tool: 'kimi' }), M)).toBeNull();
  });
  it('not without sizes, nor for another session’s task', () => {
    expect(cheaper(ip(), undefined)).toBeNull();
    expect(cheaper(ip({ delegationID: 'd' } as any), M)).toBeNull();
  });
});

describe('TaskModels.stronger: checks out of rounds', () => {
  const rv = (over: Partial<CodingTask> = {}) => task({ size: 'medium', check: failed(), ...over } as any);
  it('a size up', () => {
    expect(stronger(rv(), M)).toEqual({ size: 'large', model: 'opus' });
    expect(stronger(rv({ size: 'small' }), M)).toEqual({ size: 'medium', model: 'sonnet' });
  });
  it('only once the rounds are used, failed, not landing, budget left, a size to go up from', () => {
    expect(stronger(rv({ check: failed(1) } as any), M)).toBeNull();
    expect(stronger(rv({ check: { ...failed(), phase: 'passed' } } as any), M)).toBeNull();
    expect(stronger(rv({ landing: { phase: 'merging' } } as any), M)).toBeNull();
    expect(stronger(rv({ budget: stoppedBudget }), M)).toBeNull();
    expect(stronger(rv({ budget: { ...stoppedBudget, stoppedAt: undefined } }), M)).toEqual({ size: 'large', model: 'opus' });
    expect(stronger(rv({ size: undefined }), M)).toBeNull();
    expect(stronger(rv({ size: 'large' }), M)).toBeNull();
    expect(stronger(rv({ check: undefined }), M)).toBeNull();
  });
  it('only when it means another model', () => {
    expect(stronger(rv({ launchedModel: 'opus' }), M)).toBeNull();
    expect(stronger(rv({ tool: 'codex' }), M)).toBeNull();
    expect(stronger(rv(), undefined)).toBeNull();
    expect(stronger(rv({ delegationID: 'd' } as any), M)).toBeNull();
  });
});

describe('the card buttons', () => {
  const b = budgetOf(task({ stage: 'inProgress', budget: stoppedBudget }))!;
  const html = (props: any) => renderToStaticMarkup(React.createElement(BudgetLine, { budget: b, ...props }));
  it('“Add $5.00 on sonnet”, on its own row, when there’s a size down', () => {
    const h = html({ onRaise: () => {}, onStop: () => {}, cheaper: { size: 'medium', model: 'sonnet' } });
    expect(h).toContain('Add $5.00 on sonnet');
    expect(h.match(/bd-hrow/g)?.length).toBe(2);
    expect(html({ onRaise: () => {}, onStop: () => {} })).not.toContain(' on ');
    expect(html({ onStop: () => {}, cheaper: { size: 'medium', model: 'sonnet' } })).not.toContain('on sonnet');
    const going = budgetOf(task({ budget: { dollars: 5, spend: { dollars: 1 } } }))!;
    expect(renderToStaticMarkup(React.createElement(BudgetLine, { budget: going, onRaise: () => {}, cheaper: { size: 'medium', model: 'sonnet' } })))
      .not.toContain('on sonnet');
  });
  it('it raises as Add does, with the size', () => {
    const raise = vi.fn(), buttons: any[] = [];
    const walk = (n: any) => { if (!n || typeof n !== 'object') return; if (Array.isArray(n)) { n.forEach(walk); return; }
      if (n.props?.onClick && n.props?.size === 'small') buttons.push(n); walk(n.props?.children); };
    walk((BudgetLine as any)({ budget: b, onRaise: raise, cheaper: { size: 'small', model: 'haiku' } }));
    const ev = { stopPropagation: vi.fn() };
    buttons.forEach(x => x.props.onClick(ev));
    expect(raise.mock.calls.map(c => [Number(c[0].toFixed(2)), c[1]])).toEqual([[10.06, undefined], [10.06, 'small']]);
  });
});

describe('the routes', () => {
  const mk = () => ({ request: vi.fn(async () => ({ ok: true })), refreshSoon: vi.fn() }) as any;
  it('POST /tasks/<id>/budget {dollars, size}', async () => {
    const host = mk(), say = vi.fn();
    await setBudget(host, 'T1', 10.06, say, 'medium');
    expect(host.request).toHaveBeenCalledWith('POST', '/tasks/T1/budget', { dollars: 10.06, size: 'medium' }, { allowError: true });
    await setBudget(host, 'T1', 10.06, say);
    expect(host.request.mock.calls[1][2]).toEqual({ dollars: 10.06 });
    expect('size' in host.request.mock.calls[1][2]).toBe(false);
  });
  it('POST /tasks/<id>/size {size}, {} for none, sendBack to try it again', async () => {
    const host = mk(), say = vi.fn();
    expect(await setSize(host, 'T/1', 'small', false, say)).toBe(true);
    expect(host.request).toHaveBeenLastCalledWith('POST', '/tasks/T%2F1/size', { size: 'small' }, { allowError: true });
    await setSize(host, 'T1', undefined, false, say);
    expect(Object.keys(host.request.mock.calls[1][2])).toEqual([]);
    await setSize(host, 'T1', 'large', true, say);
    expect(host.request.mock.calls[2][2]).toEqual({ size: 'large', sendBack: true });
    expect(host.refreshSoon).toHaveBeenCalledTimes(3);
    expect(say).not.toHaveBeenCalled();
  });
  it('a refusal is said, by what was asked', async () => {
    const host = mk(), say = vi.fn();
    host.request = vi.fn(async () => ({ ok: false, error: 'Not a task' }));
    expect(await setSize(host, 'T1', 'large', true, say)).toBe(false);
    expect(say).toHaveBeenLastCalledWith(expect.objectContaining({ title: 'The task wasn’t sent back', message: 'Not a task' }));
    host.request = vi.fn(async () => ({ error: 'unknown action' }));
    expect(await setSize(host, 'T1', 'small', false, say)).toBe(false);
    expect(say).toHaveBeenLastCalledWith(expect.objectContaining({ title: 'The model wasn’t changed', message: 'unknown action' }));
    host.request = vi.fn(async () => { throw new Error('connection lost'); });
    expect(await setSize(host, 'T1', 'small', false, say)).toBe(false);
    expect(say).toHaveBeenLastCalledWith(expect.objectContaining({ message: 'connection lost' }));
  });
});

describe('the editor', () => {
  const opened = task({ stage: 'backlog', size: 'medium' });
  it('a saved task’s document never carries its size', () => {
    const s = sizeSave(opened, opened, false, true);
    expect('size' in s.doc).toBe(false);
    expect(s.set).toBeNull();
  });
  it('the user’s change, against the copy opened, goes to the size route', () => {
    expect(sizeSave({ ...opened, size: 'large' }, opened, false, true).set).toEqual({ size: 'large' });
    const none = sizeSave({ ...opened, size: undefined }, opened, false, true).set!;
    expect(none).toEqual({});
    expect('size' in none).toBe(false);
    expect(sizeSave(task({ size: 'small' }), task(), false, true).set).toEqual({ size: 'small' });
    expect(sizeSave(task({ size: 'huge' }), task(), false, true).set).toBeNull();
  });
  it('a new task carries its size in its first save', () => {
    const s = sizeSave(task({ size: 'small' }), task(), true, true);
    expect(s.doc.size).toBe('small');
    expect(s.set).toBeNull();
    expect('size' in sizeSave(task({ size: 'huge' }), task(), true, true).doc).toBe(false);
    expect('size' in sizeSave(task(), task(), true, true).doc).toBe(false);
  });
  it('a host without sizes never gets it', () => {
    expect('size' in sizeSave(task({ size: 'small' }), task(), true, false).doc).toBe(false);
    const s = sizeSave({ ...opened, size: 'large' }, opened, false, false);
    expect('size' in s.doc).toBe(false);
    expect(s.set).toBeNull();
  });
  it('the user’s size is carried over when the card moved on', () => {
    const was = task({ stage: 'backlog' }), now = task({ stage: 'inProgress', size: 'large', branchSlug: 'r2' });
    expect(rebaseDraft({ ...was, size: 'small' }, was, now).size).toBe('small');
    expect(rebaseDraft(was, was, now).size).toBe('large');
  });
});

describe('Preferences › Task sizes', () => {
  it('the field shows what’s chosen, else the default', () => {
    expect(templateModel(undefined, 'claude', 'small')).toBe('haiku');
    expect(templateModel(undefined, 'codex', 'small')).toBe('');
    expect(templateModel({ claude: { small: '' } }, 'claude', 'small')).toBe('');
    expect(templateModel({ claude: { small: 'claude-haiku-5' } }, 'claude', 'small')).toBe('claude-haiku-5');
    expect(templateModel({ claude: { small: 3 } }, 'claude', 'small')).toBe('haiku');
    expect(templateModel({ claude: { small: 'a', large: 'b' } }, 'claude', 'large')).toBe('b');
    expect(templateModel({ claude: { small: 'a' } }, 'claude', 'large')).toBe('opus');
  });
  it('an edit changes one, trimmed, and keeps the rest', () => {
    const was = { claude: { small: 'haiku', large: 'opus' }, codex: { medium: 'gpt-5.2' } };
    const now = setTemplateModel(was, 'claude', 'small', '  claude-haiku-5 ');
    expect(now).toEqual({ claude: { small: 'claude-haiku-5', large: 'opus' }, codex: { medium: 'gpt-5.2' } });
    expect(was.claude.small).toBe('haiku');
    expect(setTemplateModel(undefined, 'codex', 'large', 'gpt-5.2-pro')).toEqual({ codex: { large: 'gpt-5.2-pro' } });
  });
  it('they’re the app’s: a new workspace from the template doesn’t copy them', () => {
    expect('taskModels' in withoutAppDefaults({ name: 'x', taskModels: { claude: { small: 'a' } } })).toBe(false);
  });
});

describe('Preferences › Task sizes rows', async () => {
  const { GeneralPane } = await import('../src/features/editor/categories/General');
  const { EditorCtx } = await import('../src/features/editor/ctx');
  const render = (isTemplate: boolean, taskModels?: any, set = vi.fn()) => {
    const v: any = { doc: { taskModels }, opened: {}, set, update: () => {}, isTemplate, isNew: false, siblings: [], appTaskFinish: 'merge', appTaskCheck: false,
      host: { request: async () => ({}) }, mode: 'preferences', credentialRefs: [], globalModels: {}, storage: null, refreshStorage: () => {},
      generateSSH: false, setGenerateSSH: () => {}, setInvalid: () => {}, firewallEdited: () => {}, select: () => {}, openPreferences: () => {}, hostName: 'h' };
    return renderToStaticMarkup(React.createElement(EditorCtx.Provider, { value: v }, React.createElement(GeneralPane)));
  };
  it('each field under its size’s caption; an empty one says it’s the agent’s own model', () => {
    const h = render(true, { codex: { small: 'gpt-6-luna' } });
    expect(h.match(/ed-gsize-caption">Small</g)?.length).toBe(2);
    expect(h.match(/ed-gsize-caption">Medium</g)?.length).toBe(2);
    expect(h.match(/ed-gsize-caption">Large</g)?.length).toBe(2);
    expect(h.match(/placeholder="Agent&#x27;s own model"/g)?.length).toBe(6);
    expect(h).toContain('value="gpt-6-luna"');
    expect(h).toContain('value="haiku"');
    expect(h).toContain('Task sizes: Claude Code');
    expect(h).toContain('Task sizes: Codex');
  });
  it('only in Preferences', () => {
    expect(render(false)).not.toContain('Task sizes');
  });
});
