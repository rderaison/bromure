import { describe, it, expect, vi } from 'vitest';
import { atOnce, freeModels, groupsOf, leadLabel, leadMenu, leadOf, modelMenu, pickLabel, pickOf, routeOf, routeText } from '../src/features/boards/taskModel';
import { modelFor, sizeChoiceLabel, sizeSave, cheaper } from '../src/features/boards/sizes';
import { setSize } from '../src/features/boards/checkActions';
import { budgetOf, unpricedText } from '../src/features/boards/budget';
import type { CodingTask } from '../src/features/boards/model';

// A task's model from another source, and its planner (TaskRouteTests.swift).

const M = { claude: { small: '@server:qwen3', medium: 'sonnet', large: 'opus' }, codex: { small: '', medium: '', large: '' } };
const G = [{ place: 'server', name: 'Custom server', models: ['qwen3', 'glm-5'] }, { place: 'device', name: 'On-device', models: ['mlx/q'] },
           { place: 'openrouter', name: 'OpenRouter', models: ['z-ai/glm-5'] }];
const task = (over: Partial<CodingTask> = {}): CodingTask => ({
  id: 'T1', title: 't', details: '', stage: 'backlog', profileID: 'W1', repoPath: '~', tool: 'claude', comments: [], createdAt: '2026-12-29T00:00:00Z', ...over,
} as CodingTask);
const labels = (m: any[]) => m.filter(x => !x.separator).map(x => x.header ? `[${x.header}]` : x.label + (x.checked ? ' *' : ''));
const tool = (t: string) => ({ claude: 'Claude Code', omp: 'Omp' } as any)[t] ?? t;

describe('a route', () => {
  it('is a place and a name, and nothing a shell would read twice', () => {
    expect(routeOf('@server:qwen3:32b')).toEqual({ place: 'server', model: 'qwen3:32b' });
    expect(routeText(routeOf('@openrouter:z-ai/glm-5')!)).toBe('@openrouter:z-ai/glm-5');
    for (const bad of ['haiku', '@server:', '@:x', '@server', '@server:a b', '@server:--x', '@server:$(x)', "@server:a'b", '@Ser ver:x', '@server:x\n', '@server:é', 3, undefined])
      expect(routeOf(bad), String(bad)).toBeUndefined();
  });
  it('a size can mean one', () => {
    expect(modelFor(M, 'claude', 'small')).toBe('@server:qwen3');
    expect(sizeChoiceLabel(M, 'claude', 'small')).toBe('Small (qwen3)');
    expect(cheaper(task({ size: 'medium' }), M)).toEqual({ size: 'small', model: 'qwen3' });
  });
  it('the host’s sources; none said: an older host', () => {
    expect(groupsOf({ taskModelOptions: G })).toEqual(G);
    expect(groupsOf({})).toBeUndefined();
    expect(groupsOf({ taskModelOptions: [{ place: 'x' }, { place: 'server', name: 'n', models: ['ok', 'a b'] }] })).toEqual([{ place: 'server', name: 'n', models: ['ok'] }]);
  });
});

describe('the menus', () => {
  it('own, sizes, then each source', () => {
    const pick = vi.fn(), other = vi.fn();
    const m = modelMenu('claude', M, G, pickOf(task({ model: '@server:glm-5', size: 'large' })), pick, other);
    expect(labels(m)).toEqual(["Agent's own model", '[By size]', 'Small (qwen3)', 'Medium (sonnet)', 'Large (opus)',
      '[Custom server]', 'qwen3', 'glm-5 *', 'Other…', '[On-device]', 'mlx/q', '[OpenRouter]', 'z-ai/glm-5', 'Other…']);
    m.find(x => x.label === 'mlx/q')!.action!();
    expect(pick).toHaveBeenLastCalledWith({ model: '@device:mlx/q' });
    m.find(x => x.label === 'Other…')!.action!();
    expect(other).toHaveBeenLastCalledWith(G[0], 'glm-5');
    expect(labels(modelMenu('omp', M, G, {}, pick, other))).not.toContain('[By size]');
    expect(pickLabel({ model: '@server:glm-5' }, 'claude', M)).toBe('glm-5');
    expect(pickLabel({}, 'claude', M)).toBe("Agent's own model");
  });
  it('a planner: its agent, model and how many carry the plan out', () => {
    const set = vi.fn(), l = leadOf(task({ lead: { tool: 'claude', size: 'large', helpers: 3 } }))!;
    expect(leadLabel(l, M, tool)).toBe('Claude Code (opus), 3 helpers');
    expect(leadLabel(undefined, M, tool)).toBe('No one');
    expect([atOnce({ tool: 'x' }), atOnce({ tool: 'x', helpers: 99 }), atOnce({ tool: 'x', helpers: 0 })]).toEqual([2, 8, 1]);
    expect(leadOf(task({ lead: 'x' }))).toBeUndefined();
    const m = leadMenu(l, ['claude', 'omp', 'grok'], M, G, tool, set, () => {});
    expect(labels(m)).toEqual(['No one', '[Planner]', 'Claude Code *', 'Omp', 'grok', 'Agents at once']);
    m.find(x => x.label === 'Omp')!.submenu!.find(x => x.label === 'qwen3')!.action!();
    expect(set).toHaveBeenLastCalledWith({ tool: 'omp', model: '@server:qwen3', helpers: 3 });
    m.at(-1)!.submenu![0].action!();
    expect(set).toHaveBeenLastCalledWith({ ...l, helpers: 1 });
    expect(labels(leadMenu(undefined, ['omp'], M, G, tool, set, () => {}))).toEqual(['No one *', '[Planner]', 'Omp']);
  });
});

describe('saving and sending', () => {
  it('a new task carries it; a saved one’s change goes to the route', () => {
    const t = task({ size: 'small', model: '@server:glm-5' });
    expect(sizeSave(t, t, true, true).doc).toMatchObject({ model: '@server:glm-5' });
    expect('size' in sizeSave(t, t, true, true).doc).toBe(false);
    expect(sizeSave(t, task(), false, true).set).toEqual({ model: '@server:glm-5' });
    expect('model' in sizeSave(t, task(), false, true).doc).toBe(false);
    expect(sizeSave(t, t, false, true).set).toBeNull();
    expect(sizeSave(task(), t, false, true).set).toEqual({});
    expect(sizeSave(task({ size: 'small' }), t, false, true).set).toEqual({ size: 'small' });
  });
  it('a planner taken off is said: left out, the host would keep it', () => {
    const led = task({ lead: { tool: 'claude' } });
    expect(sizeSave({ ...led, lead: undefined }, led, false, true).doc.lead).toBeNull();
    expect('lead' in sizeSave(task(), task(), false, true).doc).toBe(false);
    expect(sizeSave(led, led, false, true).doc.lead).toEqual({ tool: 'claude' });
  });
  it('POST /tasks/<id>/size {model}', async () => {
    const host = { request: vi.fn(async () => ({ ok: true })), refreshSoon: vi.fn() } as any;
    await setSize(host, 'T1', undefined, false, vi.fn(), '@server:glm-5');
    expect(host.request).toHaveBeenLastCalledWith('POST', '/tasks/T1/size', { model: '@server:glm-5' }, { allowError: true });
  });
  it('out of budget: the user’s own models, which cost nothing', () => {
    const t = task({ stage: 'inProgress', budget: { dollars: 5, spend: { dollars: 6 }, stoppedAt: 'x' } });
    expect(freeModels(t, M, G).map(r => r.model)).toEqual(['qwen3', 'glm-5', 'mlx/q']);
    expect(freeModels(task(), M, G)).toEqual([]);
    expect(freeModels({ ...t, tool: 'grok' }, M, G)).toEqual([]);
    expect(unpricedText(budgetOf(task({ budget: { dollars: 5, spend: { unpricedTokens: 5000 }, free: true } }))!)).toBeNull();
  });
});
