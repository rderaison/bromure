import type { TranscriptItem } from '../transcript/types';

export interface Plot {
  title: string;
  kind: 'line' | 'bar' | 'point' | 'area';
  unit?: string;
  labels: string[];
  series: {name:string; values:number[]}[];
}

export interface ModMedia {path:string; title?:string; caption?:string}
export interface ModFile {path:string; note?:string}

export interface AgentMod {
  note?: string;
  charts?: Plot[];
  media?: ModMedia[];
  files?: ModFile[];
  id: string;
  title: string;
  rows: {label: string; value: string; percent?: number; tone?: 'normal' | 'warning' | 'good' | 'bad'}[];
  actions?: {label: string; prompt: string}[];
}

const text = (s: unknown, n: number) => typeof s === 'string' && !!s.trim() && [...s].length <= n;
const optional = (v: unknown, n: number) => v === undefined || text(v,n);
const path = (s: string) => text(s,4096) && s.startsWith('/') && !s.startsWith('//')
  && !s.includes('\0') && !s.split('/').includes('..');
const section = (items: unknown, valid: (item:any)=>boolean) =>
  items === undefined || (Array.isArray(items) && items.length <= 4 && items.every(valid));

function validPlot(p: Plot) {
  return text(p.title,100) && optional(p.unit,24) && ['line','bar','point','area'].includes(p.kind)
    && Array.isArray(p.labels) && p.labels.length > 0 && p.labels.length <= 128
    && p.labels.every(l=>text(l,64)) && new Set(p.labels).size === p.labels.length
    && Array.isArray(p.series) && p.series.length > 0 && p.series.length <= 6
    && new Set(p.series.map(s=>s.name)).size === p.series.length
    && p.series.every(s=>text(s.name,64) && Array.isArray(s.values) && s.values.length === p.labels.length
      && s.values.every(v=>Number.isFinite(v) && Math.abs(v) <= 1e15));
}

export function parseMod(name: string, detail: string): AgentMod | null {
  if (!/^(?:(?:mcp__)?display__|mcp__display_|(?:mcp\.)?display\.)?show_mod$/i.test(name)
      || detail.length > 65536 || new TextEncoder().encode(detail).length > 65536) return null;
  try {
    const m = JSON.parse(detail);
    if (m.rows === undefined) m.rows = [];
    if (typeof m.id !== 'string' || !/^[a-z0-9_-]{1,48}$/i.test(m.id) || !text(m.title, 100)
      || !Array.isArray(m.rows) || m.rows.length > 64 || !optional(m.note,2000)
      || !section(m.charts,validPlot)
      || !section(m.files,f=>path(f.path) && optional(f.note,500))
      || !section(m.media,f=>path(f.path) && /\.(png|jpe?g|gif|webp|heic|heif|bmp|tiff?|mp4|m4v|mov)$/i.test(f.path)
          && optional(f.title,100) && optional(f.caption,500))
      || !(m.rows.length || m.note || m.charts?.length || m.media?.length || m.files?.length)) return null;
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
