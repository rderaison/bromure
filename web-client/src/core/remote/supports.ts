// What the host says it can run and configure (/state `agents` and
// `modelProviders`, raw values). Agents and providers added after those lists
// are offered only when the host lists them: an older host refuses a whole
// profile or Models save that names one it doesn't know. The ones before the
// lists every host knows.

import type { RemoteState } from './types';

type Lists = Pick<RemoteState, 'agents' | 'modelProviders'> | null | undefined;
const LISTED_AGENTS = new Set(['muse']);
const LISTED_PROVIDERS = new Set(['meta']);
const lists = (l: unknown, id: string) => Array.isArray(l) && l.includes(id);

export const hostHasAgent = (s: Lists, agent: string): boolean => !LISTED_AGENTS.has(agent) || lists(s?.agents, agent);
export const hostHasProvider = (s: Lists, p: string): boolean => !LISTED_PROVIDERS.has(p) || lists(s?.modelProviders, p);
