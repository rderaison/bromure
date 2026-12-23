import { describe, it, expect, vi } from 'vitest';

// The editor's modules read these as they load.
vi.hoisted(() => {
  (globalThis as any).window ??= globalThis;
  (globalThis as any).location ??= { search: '' };
});

import { hostHasAgent, hostHasProvider } from '../src/core/remote/supports';
import { agentsFor } from '../src/features/newsession/agents';
import { canRoute, canRun, decodeSettings, encodeSettings, modelRef, wireSource, SUPPORTS_SUBSCRIPTION, type Settings } from '../src/features/editor/categories/ModelsShared';
import { legUsable } from '../src/features/editor/categories/Fusion';
import { importEnvText, applyEnvImport } from '../src/features/editor/categories/CredentialsEnvImport';
import { locateBlock } from '../src/features/stage/transcript/guestCommands';
import { parseTranscript } from '../src/features/stage/transcript/parse';
import { agentKind } from '../src/features/sidebar/model';
import { reliableDone, toolName } from '../src/features/boards/model';

// Muse Code (Meta's `muse`): offered only when the host lists it, because an
// older host refuses a whole profile or Models save that names it; runs
// Meta's models and nothing else.

const NEW = { agents: ['claude', 'codex', 'muse'], modelProviders: ['anthropic', 'meta'] };
const ref = (source: any, modelID = 'm') => ({ source: wireSource(source), modelID, capabilities: {}, capabilitiesOverridden: false });
const settings = (p: Partial<Settings>): Settings => ({ ...decodeSettings({}), ...p });
const meta = { provider: 'meta' as const, apiKey: 'k', useSubscription: false };

describe('offering Muse Code', () => {
  it('needs the host to list the agent and the provider', () => {
    expect(hostHasAgent(NEW, 'muse') && hostHasProvider(NEW, 'meta')).toBe(true);
    for (const old of [null, {}, { agents: ['claude'], modelProviders: ['anthropic'] }]) {
      expect(hostHasAgent(old, 'muse') || hostHasProvider(old, 'meta')).toBe(false);
      expect(agentsFor(old).map(a => a.id)).toEqual(['claude', 'codex', 'grok', 'kimi', 'omp', 'hermes']);
    }
    expect(agentsFor(NEW).map(a => a.id)).toContain('muse');
  });

  it('still offers the agents every host knows when it sends no lists', () => {
    expect(hostHasAgent({}, 'kimi') && hostHasProvider({}, 'moonshot')).toBe(true);
  });

  it('goes by a Sidecar machine\'s own list there, and by the host\'s elsewhere', () => {
    const host = { ...NEW, workspaces: [{ id: 'vm' }, { id: 'old', hostKind: 'agent-host' },
      { id: 'pc', hostKind: 'agent-host', agents: ['claude', 'hermes', 'muse'] }] };
    const ids = (s: any, w?: string) => agentsFor(s, w).map(a => a.id).sort();
    expect(ids(host, 'pc')).toEqual(['claude', 'hermes', 'muse']);
    expect(ids(host, 'old')).toEqual(['claude', 'codex', 'grok', 'kimi', 'omp']);
    expect(ids(host, 'vm')).toEqual(ids(host));
    // An older host would refuse Muse, whatever its machine runs.
    expect(ids({ workspaces: host.workspaces }, 'pc')).toEqual(['claude', 'hermes']);
  });

  const ctx = (state: any) => {
    const doc: any = { tool: 'claude' }, globalModels: any = { providers: [] };
    return { doc, globalModels, credentialRefs: [], host: { state }, update: (fn: any) => fn(doc), setGlobalModels: (fn: any) => fn(globalModels) } as any;
  };
  it('imports META_API_KEY as Meta\'s key, or as a plain variable on an older host', () => {
    const c = ctx(NEW), r = importEnvText(c, 'META_API_KEY=abc', '.env') as any;
    expect(r.recognized[0].slot).toEqual({ k: 'toolKey', tool: 'muse' });
    applyEnvImport(c, r);
    expect(c.globalModels.providers).toEqual([{ provider: 'meta', apiKey: 'abc', useSubscription: false }]);
    const old = importEnvText(ctx({}), 'META_API_KEY=abc', '.env') as any;
    expect([old.recognized.length, old.unrecognized[0].name]).toEqual([0, 'META_API_KEY']);
  });
});

describe('Muse Code\'s models', () => {
  it('runs on Meta only; a Meta key also powers the agents that speak OpenAI', () => {
    for (const p of ['anthropic', 'openai', 'bedrock', 'openrouter', 'custom', 'nous'] as const) expect(canRoute(p, 'muse', 'meta')).toBe(false);
    expect(canRoute('meta', 'muse', 'meta')).toBe(true);
    expect(canRoute('meta', 'codex', 'openai')).toBe(true);
    expect(canRoute('meta', 'claude', 'anthropic')).toBe(false);
    expect(canRun('muse', { kind: 'localServer' }) || canRun('muse', { kind: 'localRun', id: 'x' })).toBe(false);
    expect(canRun('codex', { kind: 'localServer' })).toBe(true);
    expect(SUPPORTS_SUBSCRIPTION.has('meta')).toBe(false);
  });

  it('ignores a Default on another provider', () => {
    const s = settings({ tiers: { medium: ref({ kind: 'localServer' }) } });
    expect(modelRef(s, 'muse')).toBeUndefined();
    expect(modelRef(s, 'codex')).toBeDefined();
    const own = settings({ tiers: s.tiers, agentTiers: { muse: { medium: ref({ kind: 'provider', p: 'meta' }, 'muse-spark-1.3') } } });
    expect(modelRef(own, 'muse')?.modelID).toBe('muse-spark-1.3');
    expect(decodeSettings(encodeSettings(own)).agentTiers.muse).toEqual(own.agentTiers.muse);
  });

  it('is a Fusion leg with a Meta key, whatever the Default is', () => {
    const tiers = { medium: ref({ kind: 'localServer' }) };
    expect(legUsable({ tool: 'claude' }, 'muse', settings({ providers: [meta], tiers }), new Set())).toBe(true);
    expect(legUsable({ tool: 'claude' }, 'muse', settings({ tiers }), new Set())).toBe(false);
  });
});

describe('a Muse Code session', () => {
  it('has its transcript found where its hook mirrors it, and read as Claude\'s', () => {
    expect(locateBlock('/home/u/p', 0, 'muse')).toContain('$HOME/.bromure/muse-transcripts/$m1');
    expect(locateBlock('/home/u/p', 0, null)).toContain('"$th" "$tm"');
    const line = JSON.stringify({ type: 'user', timestamp: '2026-12-17T00:00:00Z', message: { role: 'user', content: 'hi' } });
    expect(parseTranscript(line, 'muse').items[0].kind).toMatchObject({ t: 'userText', text: 'hi' });
  });

  it('is named and recognized', () => {
    expect([agentKind('muse'), toolName('muse'), reliableDone('muse')]).toEqual(['muse', 'Muse Code', true]);
  });
});
