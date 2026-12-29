// Task sizes (TaskSize.swift): how much model a task needs — small, medium
// or large, or none (its agent's own model). Which model each size means is
// the workspace's: its /state row's `taskModels` {claude: {small, medium,
// large}, codex: {…}}, resolved by the host ("" = the agent's own model). A
// row without `taskModels` is an older host's: no sizes, `size` never sent.
//
// Routes: POST /tasks/<id>/size {size} or {} (none), {sendBack: true} to send
// a reviewed task back on it; POST /tasks/<id>/budget {dollars, size} to go
// on with another size. Only a new task's first save carries `size`.

import type { CodingTask } from './model';
import { checkOf } from './check';
import { budgetOf } from './budget';

export type TaskSize = 'small' | 'medium' | 'large';
export const SIZES: readonly TaskSize[] = ['small', 'medium', 'large'];
/** The agents started on a model of the user's choosing. */
export const SIZED_TOOLS = ['claude', 'codex'] as const;
/** Claude's own names; Codex has none until the user picks. */
export const DEFAULT_MODELS: Record<string, Record<TaskSize, string>> = { claude: { small: 'haiku', medium: 'sonnet', large: 'opus' } };
/** TaskCheck.maxSendBacks. */
const MAX_SEND_BACKS = 2;

export const sizeLabel = (s: TaskSize) => ({ small: 'Small', medium: 'Medium', large: 'Large' })[s];
export const larger = (s: TaskSize): TaskSize | undefined => s === 'small' ? 'medium' : s === 'medium' ? 'large' : undefined;
export const smaller = (s: TaskSize): TaskSize | undefined => s === 'large' ? 'medium' : s === 'medium' ? 'small' : undefined;
export const sizeOf = (t: CodingTask): TaskSize | undefined => SIZES.includes(t.size as TaskSize) ? t.size as TaskSize : undefined;

export const SIZE_EXPLANATION = "The model a task's agent starts on, by the task's size. Leave one empty to use the agent's own model.";

/** TaskModels.isModel: a word of the agent's command line — a name, never
 *  an option, a pattern or two words. */
export function isModel(s: unknown): s is string {
  return typeof s === 'string' && s.length <= 80 && /^[A-Za-z0-9][A-Za-z0-9._:/-]*$/.test(s);
}

export type Models = Record<string, Partial<Record<TaskSize, string>>>;

/** The workspace row's models; undefined: its host has no sizes. */
export function modelsOf(ws: unknown): Models | undefined {
  const m = (ws as any)?.taskModels;
  return m && typeof m === 'object' && !Array.isArray(m) ? m as Models : undefined;
}

/** The model a size means for `tool` there; undefined: the agent's own. */
export function modelFor(models: Models, tool: string, size: TaskSize): string | undefined {
  if (!(SIZED_TOOLS as readonly string[]).includes(tool)) return undefined;
  const m = models[tool]?.[size];
  return isModel(m) || isRoute(m) ? m : undefined;
}
/** A size can mean another source's model (taskModel.ts `routeOf`). */
const isRoute = (m: unknown): m is string => typeof m === 'string' && /^@[a-z]{1,20}:[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,199}$/.test(m);
const shown = (m: string) => isRoute(m) ? m.slice(m.indexOf(':') + 1) : m;

/** "Small (haiku)"; without a model, the size alone. */
export const sizeChoiceLabel = (models: Models, tool: string, s: TaskSize) => {
  const m = modelFor(models, tool, s);
  return m ? `${sizeLabel(s)} (${shown(m)})` : sizeLabel(s);
};

/** Whether the editor offers a Size menu: the host has sizes, and the
 *  agent is one started on a chosen model. */
export const offersSize = (models: Models | undefined, tool: string) =>
  !!models && (SIZED_TOOLS as readonly string[]).includes(tool);

export interface Choice { size: TaskSize; model: string }

/** The sizes apply to the task here: the host has them, and the task isn't
 *  someone else's session's (CodingKanbanView `models(for:)`). */
const applies = (t: CodingTask, models: Models | undefined): models is Models => !!models && !t.delegationID;

/** TaskModels.cheaper: a size down for a task that ran out of budget (from
 *  its agent's own model: medium), when it means another model. */
export function cheaper(t: CodingTask, models: Models | undefined): Choice | null {
  if (!applies(t, models)) return null;
  const cur = sizeOf(t);
  const s = cur == null ? 'medium' : smaller(cur);
  const m = s && modelFor(models, t.tool, s);
  return s && m && m !== t.launchedModel ? { size: s, model: shown(m) } : null;
}

/** TaskModels.stronger: a size up for a task whose checks used up their
 *  rounds, while its budget lasts. */
export function stronger(t: CodingTask, models: Models | undefined): Choice | null {
  if (!applies(t, models)) return null;
  const c = checkOf(t);
  if (!c || c.phase !== 'failed' || (c.sentBack ?? 0) < MAX_SEND_BACKS || t.landing || budgetOf(t)?.stopped) return null;
  const cur = sizeOf(t);
  const s = cur && larger(cur);
  const m = s && modelFor(models, t.tool, s);
  return s && m && m !== t.launchedModel ? { size: s, model: shown(m) } : null;
}

/** What an editor save sends for the size: a new task carries it in its
 *  first save; a saved task's document never does, and the user's change
 *  (against the copy the editor opened) goes to the size route. A host
 *  without sizes gets neither. */
export function sizeSave(draft: CodingTask, base: CodingTask, isNew: boolean, hasSizes: boolean):
  { doc: CodingTask; set: { size?: TaskSize; model?: string } | null } {
  const { size: _s, model: _m, ...rest } = draft;
  // No planner any more is said: left out, the host keeps the one it has.
  const doc = base.lead && !draft.lead ? { ...rest, lead: null } : rest;
  void _s; void _m;
  // Another source's model wins over a size, as on the host.
  const model = isRoute(draft.model) ? draft.model : undefined;
  const want = model ? undefined : sizeOf(draft);
  if (!hasSizes) return { doc: doc as CodingTask, set: null };
  const chosen = model ? { model } : want ? { size: want } : {};
  if (isNew) return { doc: { ...doc, ...chosen } as CodingTask, set: null };
  const was = isRoute(base.model) ? base.model : undefined;
  if (model === was && (model || want === sizeOf(base))) return { doc: doc as CodingTask, set: null };
  return { doc: doc as CodingTask, set: chosen };
}

/** Preferences › Task sizes: the field's value (what's chosen, else the
 *  default) and the template's map with one changed. */
export const templateModel = (chosen: unknown, tool: string, size: TaskSize): string => {
  const v = (chosen as any)?.[tool]?.[size];
  return typeof v === 'string' ? v : DEFAULT_MODELS[tool]?.[size] ?? '';
};
export function setTemplateModel(chosen: unknown, tool: string, size: TaskSize, model: string): Models {
  const was: Models = chosen && typeof chosen === 'object' ? chosen as Models : {};
  return { ...was, [tool]: { ...was[tool], [size]: model.trim() } };
}
