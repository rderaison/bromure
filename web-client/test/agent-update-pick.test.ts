import { describe, it, expect, beforeEach } from 'vitest';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  allOn, available, chosenRows, chosenTools, failureNote, isOn, loadSkipped, parseUpdate, pickTools, powerNote,
  retryBody, saveSkipped, setAll, startBody, toggleRow, toggleTool, type Skipped, type UpdateRow,
} from '../src/features/machines/agentUpdate';
import { SF } from '../src/ui/icons';

// A minimal localStorage (vitest runs in node).
const store = new Map<string, string>();
(globalThis as any).localStorage = {
  getItem: (k: string) => store.get(k) ?? null, setItem: (k: string, v: string) => void store.set(k, String(v)),
  removeItem: (k: string) => void store.delete(k), clear: () => store.clear(),
};

const row = (id: string, tools: string[], power: UpdateRow['power'] = 'on'): UpdateRow =>
  ({ id, name: id, phase: 'queued', power, agents: tools.map(tool => ({ tool, phase: 'waiting' as const })), restarted: 0, pending: 0 });
const none: Skipped = { tools: [], workspaces: [] };
// AgentUpdatePreview's rows.
const rows = [row('platform', ['claude', 'codex']), row('payments', ['claude']), row('research', ['claude', 'kimi'], 'suspended'),
              row('website', ['codex']), row('studio', ['claude']), row('office', ['claude', 'codex'], 'offline')];

describe('agent update plan', () => {
  it('reads a plan answer as a plan, and a live state without one', () => {
    const plan = parseUpdate({ running: false, cancelled: false, plan: true, rows: [{ id: 'a', name: 'A', phase: 'queued', power: 'off', agents: [{ tool: 'claude', phase: 'waiting' }], restarted: 0, pending: 0, manual: 0 }] });
    expect(plan?.plan).toBe(true);
    expect(plan?.rows[0].power).toBe('off');
    expect(parseUpdate({ running: true, cancelled: false, rows: [] })?.plan).toBeUndefined();
  });

  it('offers every agent found, in the app order', () => {
    expect(pickTools(rows)).toEqual(['claude', 'codex', 'kimi']);
  });

  it('ticks everything available by default; offline is never on', () => {
    expect(chosenRows(rows, none)).toEqual(['platform', 'payments', 'research', 'website', 'studio']);
    expect(available(rows[5], none)).toBe(false);
    expect(allOn(rows, none)).toBe(true);
    expect(startBody(rows, none)).toEqual({ action: 'start', workspaces: ['platform', 'payments', 'research', 'website', 'studio'], tools: ['claude', 'codex', 'kimi'] });
  });

  it('a workspace with none of the ticked agents drops out', () => {
    const s = toggleTool(none, 'codex');
    expect(available(rows[3], s)).toBe(false);          // Website: Codex only
    expect(isOn(rows[0], s)).toBe(true);                // Platform still has Claude
    expect(chosenTools(rows, s)).toEqual(['claude', 'kimi']);
    expect(startBody(rows, s)?.workspaces).not.toContain('website');
  });

  it('Update is off when nothing would be updated', () => {
    let s = toggleTool(toggleTool(toggleTool(none, 'claude'), 'codex'), 'kimi');
    expect(startBody(rows, s)).toBeNull();
    s = setAll(rows, none, false);
    expect(chosenRows(rows, s)).toEqual([]);
    expect(startBody(rows, s)).toBeNull();
  });

  it('Select All / Deselect All cover only the available rows', () => {
    const off = setAll(rows, toggleRow(none, 'payments'), false);
    expect(off.workspaces).not.toContain('office');
    expect(allOn(rows, off)).toBe(false);
    const on = setAll(rows, off, true);
    expect(allOn(rows, on)).toBe(true);
    expect(on.workspaces).toEqual([]);
  });

  it('says why a row is different', () => {
    expect(powerNote(rows[2])).toBe('Started for the update, then put back');
    expect(powerNote(row('x', ['claude'], 'off'))).toBe('Started for the update, then put back');
    expect(powerNote(rows[5])).toBe('Not connected');
    expect(powerNote(rows[0])).toBeNull();
  });
});

describe('agent update choice is remembered per server', () => {
  beforeEach(() => store.clear());
  it('saves and loads what was left out, per server', () => {
    saveSkipped('srv-a', { tools: ['kimi'], workspaces: ['payments'] });
    expect(loadSkipped('srv-a')).toEqual({ tools: ['kimi'], workspaces: ['payments'] });
    expect(loadSkipped('srv-b')).toEqual({ tools: [], workspaces: [] });
  });
  it('a damaged entry reads as nothing left out', () => {
    store.set('agentUpdate.skipped.srv-a', '{"tools": 3, "workspaces": ["x", 4]}');
    expect(loadSkipped('srv-a')).toEqual({ tools: [], workspaces: ['x'] });
    store.set('agentUpdate.skipped.srv-a', 'not json');
    expect(loadSkipped('srv-a')).toEqual({ tools: [], workspaces: [] });
  });
});

describe('agent update requests', () => {
  it('Try Again sends the failed workspaces with the same agents', () => {
    expect(retryBody(['a'], ['claude'], [])).toEqual({ action: 'start', workspaces: ['a'], tools: ['claude'] });
  });
  it('an update found under way retries with the agents its rows show', () => {
    expect(retryBody(['a'], null, [row('a', ['codex']), row('b', ['claude'])])).toEqual({ action: 'start', workspaces: ['a'], tools: ['claude', 'codex'] });
  });
  it('nothing failed: Try Again asks for a fresh plan', () => {
    expect(retryBody([], ['claude'], [])).toEqual({ action: 'plan' });
  });
  it('a 400 to plan, like a 404, means an older server', () => {
    const old = 'Update Bromure on ark first: it can’t update agents from here yet.';
    expect(failureNote('ark', 400, 'plan', 'Unknown action', false)).toBe(old);
    expect(failureNote('ark', 404, 'start', undefined, false)).toBe(old);
    expect(failureNote('ark', 400, 'start', 'Bad tools', false)).toBe('Bad tools');
    expect(failureNote('ark', undefined, 'status', undefined, true)).toBe('ark isn’t answering. Its update carries on.');
  });
});

describe('SF fill', () => {
  const fill = (name: string) => /fill="currentColor"/.test(renderToStaticMarkup(React.createElement(SF, { name })));
  it('play/pause/stop.fill are solid', () => {
    expect(fill('play.fill')).toBe(true);
    expect(fill('stop.fill')).toBe(true);
  });
  it('their circle forms keep the symbol visible', () => {
    expect(fill('play.circle.fill')).toBe(false);
    expect(fill('pause.circle.fill')).toBe(false);
  });
});
