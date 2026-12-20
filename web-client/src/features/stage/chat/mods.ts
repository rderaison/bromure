import type { TranscriptItem } from '../transcript/types';

export interface AgentMod {
  id: string;
  title: string;
  rows: {label: string; value: string; percent?: number; tone?: 'normal' | 'warning' | 'good' | 'bad'}[];
  actions?: {label: string; prompt: string}[];
}

const text = (s: unknown, n: number) => typeof s === 'string' && !!s.trim() && [...s].length <= n;
export function parseMod(name: string, detail: string): AgentMod | null {
  if (!/^(?:(?:mcp__)?display__|mcp__display_|(?:mcp\.)?display\.)?show_mod$/i.test(name)
      || detail.length > 65536 || new TextEncoder().encode(detail).length > 65536) return null;
  try {
    const m = JSON.parse(detail);
    if (typeof m.id !== 'string' || !/^[a-z0-9_-]{1,48}$/i.test(m.id) || !text(m.title, 100)
      || !Array.isArray(m.rows) || !m.rows.length || m.rows.length > 64) return null;
    for (const r of m.rows) {
      if (!text(r.label, 100) || !text(r.value, 500)
          || (r.percent != null && (!Number.isInteger(r.percent) || r.percent < 0 || r.percent > 100))
          || (r.tone != null && !['normal','good','warning','bad'].includes(r.tone))) return null;
    }
    if (m.actions != null) {
      if (!Array.isArray(m.actions) || m.actions.length > 8) return null;
      for (const a of m.actions) if (!text(a.label, 60) || !text(a.prompt, 2000)) return null;
    }
    return m;
  } catch { return null; }
}

export function latestMods(items: TranscriptItem[]) {
  const found = new Map<string, AgentMod>();
  for (let i = items.length - 1; i >= 0 && found.size < 24; i--) {
    const k = items[i].kind;
    if (k.t !== 'toolUse') continue;
    const mod = parseMod(k.name, k.detail);
    if (mod && !found.has(mod.id)) found.set(mod.id, mod);
  }
  return [...found.values()];
}
