// A task's model (TaskRoute.swift, TaskLead.swift): its agent's own, a
// size's, or one of another source — "@server:qwen3:32b" (the user's own
// server), "@device:<repo>" (on the host's machine), "@openrouter:<id>".
// `task.model` keeps that text and wins over `task.size`. The workspace row's
// `taskModelOptions` [{place, name, models}] lists the sources; without it
// the host is older, and knows neither those nor planners.
//
// A planner (`task.lead` {tool, size?, model?, helpers?}): it splits the task
// into phases, which the task's own agent carries out, `helpers` at a time.

import type { MenuItem } from '../../ui/kit';
import type { CodingTask } from './model';
import { SIZES, SIZED_TOOLS, modelFor, sizeChoiceLabel, sizeOf, type Models, type TaskSize } from './sizes';
import { budgetOf } from './budget';

/** The agents that can run on another source's model (TaskModels.routed). */
export const ROUTED_TOOLS = [...SIZED_TOOLS, 'omp'] as readonly string[];
export const HELPER_CHOICES = [1, 2, 3, 4, 6, 8] as const;
export const OWN_MODEL = "Agent's own model";
export const MODEL_HELP = "The model this task's agent runs on. The workspace's other agents keep theirs. A task under way changes model the next time it's given something to do.";
export const LEAD_HELP = "A strong agent plans the task and splits it into phases; the task's own agent, a cheaper one, carries them out, several at a time. Each phase comes to Review.";

export interface Route { place: string; model: string }
export interface ModelGroup { place: string; name: string; models: string[] }
export interface Lead { tool: string; size?: TaskSize; model?: string; helpers?: number }
/** What's picked in a model menu. */
export interface Pick { size?: TaskSize; model?: string }

export const isModelName = (s: unknown): s is string =>
  typeof s === 'string' && s.length <= 200 && /^[A-Za-z0-9][A-Za-z0-9._:/@+-]*$/.test(s) && !s.includes('\n');

export function routeOf(text: unknown): Route | undefined {
  const m = typeof text === 'string' ? /^@([a-z]{1,20}):([^\n]+)$/.exec(text) : null;
  return m && isModelName(m[2]) ? { place: m[1], model: m[2] } : undefined;
}
export const routeText = (r: Route) => `@${r.place}:${r.model}`;
/** A model as people read it: without where it runs. */
export const modelName = (m: string) => routeOf(m)?.model ?? m;
const isFree = (place: string) => place === 'server' || place === 'device';

export function groupsOf(ws: unknown): ModelGroup[] | undefined {
  const g = (ws as any)?.taskModelOptions;
  if (!Array.isArray(g)) return undefined;
  return g.filter(x => typeof x?.place === 'string' && typeof x?.name === 'string' && Array.isArray(x?.models))
    .map(x => ({ place: x.place, name: x.name, models: x.models.filter(isModelName) }));
}

/** The host lets this agent's model be picked. */
export const offersModel = (models: Models | undefined, tool: string) => !!models && ROUTED_TOOLS.includes(tool);

/** What a menu button says is picked. */
export const pickLabel = (p: Pick, tool: string, models: Models) =>
  routeOf(p.model)?.model ?? (p.size ? sizeChoiceLabel(models, tool, p.size) : OWN_MODEL);

export const pickOf = (t: { size?: string; model?: unknown }): Pick =>
  ({ size: sizeOf(t as CodingTask), model: routeOf(t.model) ? t.model as string : undefined });

/** TaskModelItems: the menu. `other` asks for a name (`now`: the one there). */
export function modelMenu(tool: string, models: Models, groups: ModelGroup[] | undefined, p: Pick | null,
                          pick: (p: Pick) => void, other: (g: ModelGroup, now: string) => void): MenuItem[] {
  const now = p && routeOf(p.model);
  const items: MenuItem[] = [{ label: OWN_MODEL, checked: !!p && !now && !p.size, action: () => pick({}) }];
  if ((SIZED_TOOLS as readonly string[]).includes(tool)) {
    items.push({ separator: true }, { header: 'By size' });
    for (const s of SIZES) items.push({ label: sizeChoiceLabel(models, tool, s), checked: !!p && !now && p.size === s, action: () => pick({ size: s }) });
  }
  for (const g of groups ?? []) {
    items.push({ separator: true }, { header: g.name });
    for (const m of g.models) items.push({ label: m, checked: now?.place === g.place && now.model === m, action: () => pick({ model: routeText({ place: g.place, model: m }) }) });
    // An on-device one has to be installed.
    if (g.place !== 'device') items.push({ label: 'Other…', action: () => other(g, now?.place === g.place ? now.model : '') });
  }
  return items;
}

/** The task's planner; undefined: none. */
export function leadOf(t: CodingTask): Lead | undefined {
  const l = t.lead as any;
  if (!l || typeof l !== 'object' || typeof l.tool !== 'string') return undefined;
  return { tool: l.tool, ...pickOf(l), ...(typeof l.helpers === 'number' ? { helpers: l.helpers } : {}) };
}
export const atOnce = (l: Lead) => Math.min(8, Math.max(1, Math.trunc(l.helpers ?? 2)));

/** "Claude Code (opus), 2 helpers" */
export function leadLabel(l: Lead | undefined, models: Models, toolName: (t: string) => string): string {
  if (!l) return 'No one';
  const m = routeOf(l.model)?.model ?? (l.size && modelName(modelFor(models, l.tool, l.size) ?? ''));
  return `${toolName(l.tool)}${m ? ` (${m})` : ''}${atOnce(l) > 1 ? `, ${atOnce(l)} helpers` : ''}`;
}

export function leadMenu(l: Lead | undefined, tools: string[], models: Models, groups: ModelGroup[], toolName: (t: string) => string,
                         set: (l: Lead | undefined) => void, other: (tool: string, g: ModelGroup, now: string) => void): MenuItem[] {
  const keep = l?.helpers != null ? { helpers: l.helpers } : {};
  const items: MenuItem[] = [{ label: 'No one', checked: !l, action: () => set(undefined) }, { separator: true }, { header: 'Planner' }];
  for (const tool of tools) {
    if (!ROUTED_TOOLS.includes(tool)) { items.push({ label: toolName(tool), checked: l?.tool === tool, action: () => set({ tool, ...keep }) }); continue; }
    items.push({ label: toolName(tool), checked: l?.tool === tool,
      submenu: modelMenu(tool, models, groups, l?.tool === tool ? l : null, p => set({ tool, ...p, ...keep }), (g, now) => other(tool, g, now)) });
  }
  if (l) items.push({ separator: true }, { label: 'Agents at once',
    submenu: HELPER_CHOICES.map(n => ({ label: String(n), checked: atOnce(l) === n, action: () => set({ ...l, helpers: n }) })) });
  return items;
}

/** Models that cost nothing a task out of budget could go on with. */
export function freeModels(t: CodingTask, models: Models | undefined, groups: ModelGroup[] | undefined): Route[] {
  if (!budgetOf(t)?.stopped || !offersModel(models, t.tool) || t.delegationID) return [];
  return (groups ?? []).filter(g => isFree(g.place)).flatMap(g => g.models.map(model => ({ place: g.place, model })));
}
