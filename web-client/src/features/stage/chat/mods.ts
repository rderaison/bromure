import type { TranscriptItem } from '../transcript/types';

export interface Plot {
  title: string;
  kind: 'line' | 'bar' | 'point' | 'area';
  unit?: string;
  labels: string[];
  series: {name:string; values:number[]}[];
}

export interface FlowLink {source:string; target:string; value:number}
export interface TimelineTask {name:string; start:string; end:string; progress?:number; dependsOn?:string[]}
export interface Sankey {title:string; unit?:string; kind:'sankey'; links:FlowLink[]}
export interface Gantt {title:string; unit?:string; kind:'gantt'; tasks:TimelineTask[]}
export type ModPlot = Plot | Gantt | Sankey;

export interface ModMedia {path:string; title?:string; caption?:string}
export interface ModFile {path:string; note?:string}

export interface AgentMod {
  note?: string;
  charts?: ModPlot[];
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

function levels(inputs:Map<string,Set<string>>) {
  const result = new Map<string,number>();
  while(result.size < inputs.size) {
    const before = result.size;
    for (const [name, deps] of inputs) {
      if(result.has(name) || ![...deps].every(n=>result.has(n))) continue;
      result.set(name,1+Math.max(-1,...[...deps].map(n=>result.get(n)!)));
    }
    if (result.size === before) return null;
  }
  return result;
}
export function flowLevels(links:FlowLink[]) {
  const inputs = new Map<string,Set<string>>();
  for (const {source,target} of links) {
    if(!inputs.has(source)) inputs.set(source,new Set());
    if(!inputs.has(target)) inputs.set(target,new Set());
    inputs.get(target)!.add(source);
  }
  if (inputs.size > 40) return null;
  const depth = levels(inputs);
  return depth && Math.max(...depth.values()) < 8 ? depth : null;
}
function date(value:string) {
  return typeof value==='string' && /^[1-9]\d{3}-\d{2}-\d{2}$/.test(value)
    && Number.isFinite(Date.parse(value)) && new Date(value).toISOString().slice(0,10)===value;
}
function validPlot(p: ModPlot) {
  if (!text(p.title,100) || !optional(p.unit,24)) return false;
  if (p.kind==='sankey' || p.kind==='gantt') {
    if ('labels' in p || 'series' in p) return false;
    if(p.kind==='sankey') {
      return !('tasks' in p) && Array.isArray(p.links) && p.links.length>0 && p.links.length<=64
        && p.links.every(l=>text(l.source,64) && text(l.target,64) && Number.isFinite(l.value) && l.value>=1e-12 && l.value<=1e15)
        && !!flowLevels(p.links);
    }
    if ('links' in p || !Array.isArray(p.tasks) || !p.tasks.length || p.tasks.length>64) return false;
    const inputs = new Map<string,Set<string>>();
    for(const t of p.tasks) {
      const deps = t.dependsOn ?? [];
      if(!text(t.name,64) || inputs.has(t.name) || !date(t.start) || !date(t.end) || t.end<t.start
        || !Array.isArray(deps) || deps.length>8 || new Set(deps).size!==deps.length
        || (t.progress!==undefined && (!Number.isInteger(t.progress)||t.progress<0||t.progress>100))) return false;
      inputs.set(t.name,new Set(deps));
    }
    return !!levels(inputs);
  }
  if ('links' in p || 'tasks' in p) return false;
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
