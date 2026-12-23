// What the host says it can run and configure (/state `agents` and
// `modelProviders`, raw values). Agents and providers added after those lists
// are offered only when the host lists them: an older host refuses a whole
// profile or Models save that names one it doesn't know. The ones before the
// lists every host knows.

import type { RemoteState } from './types';

type Lists = Pick<RemoteState, 'agents' | 'modelProviders'> & { workspaces?: unknown } | null | undefined;
const LISTED_AGENTS = new Set(['muse']);
const LISTED_PROVIDERS = new Set(['meta']);
const lists = (l: unknown, id: string) => Array.isArray(l) && l.includes(id);

// A plain Mac or PC (Bromure Sidecar) sends its own list with its workspace
// entry; one from before that had neither of these.
const NEW_ON_MACHINES = new Set(['hermes', 'muse']);
const machine = (s: Lists, workspace?: string): { agents?: unknown } | undefined =>
  workspace && Array.isArray(s?.workspaces)
    ? s.workspaces.find(w => w?.id === workspace && w.hostKind === 'agent-host') : undefined;

/** On `workspace`, or on any when none is given. */
export function hostHasAgent(s: Lists, agent: string, workspace?: string): boolean {
  const m = machine(s, workspace);
  if (m && !(Array.isArray(m.agents) && m.agents.length ? m.agents.includes(agent) : !NEW_ON_MACHINES.has(agent))) return false;
  return !LISTED_AGENTS.has(agent) || lists(s?.agents, agent);
}
export const hostHasProvider = (s: Lists, p: string): boolean => !LISTED_PROVIDERS.has(p) || lists(s?.modelProviders, p);
