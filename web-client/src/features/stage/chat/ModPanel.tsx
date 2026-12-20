import {ModChart} from './ModChart';
import {ModDownload,ModPreview} from './ModAssets';
import {createContext, useContext, useMemo, useState} from 'react';
import {latestMods, type AgentMod} from './mods';
import type {TranscriptItem} from '../transcript/types';

export const ModSession = createContext('');
export function ModPanel({mod}: {mod: AgentMod}) {
  const session = useContext(ModSession);
  const [filter, setFilter] = useState('');
  const [prompt, setPrompt] = useState('');
  return <section className="ac-mod">
    <header><strong>{mod.title}</strong><small>Agent mod</small></header>
    <div>{mod.actions?.map((a,i) => <button className="btn small" key={i} onClick={() => setPrompt(a.prompt)}>{a.label}</button>)}</div>
    {prompt && <div><p>{prompt}</p><button className="btn small" onClick={() => setPrompt('')}>Cancel</button>
      {session && <button className="btn small" onClick={() => {
        window.dispatchEvent(new CustomEvent('bromure:mod-draft', {detail: {session,prompt}}));
        setPrompt('');
      }}>Add to draft</button>}</div>}
    {mod.note && <p>{mod.note}</p>}
    {mod.charts?.map((plot,i)=><ModChart key={i} plot={plot}/>)}
    {mod.media?.map((item,i)=><ModPreview key={i+item.path} item={item}/>)}
    {mod.files?.map((item,i)=><ModDownload key={i+item.path} item={item}/>)}
    {mod.rows.length > 4 && <input placeholder="Filter rows" value={filter} onChange={e => setFilter(e.target.value)} />}
    {mod.rows.map((r,i) => (r.label+' '+r.value).toLowerCase().includes(filter.toLowerCase()) &&
      <div key={i}><div className="ac-mod-row"><span>{r.label}</span><span data-tone={r.tone}>{r.value}</span></div>
      {r.percent != null && <progress value={r.percent} max={100} aria-label={r.label}/>}</div>)}
  </section>;
}

export function ModShelf({items}: {items: TranscriptItem[]}) {
  const key = 'agent-mod.pin.' + useContext(ModSession);
  const mods = useMemo(() => latestMods(items), [items]);
  const [pin, setPin] = useState(() => { try { return localStorage.getItem(key) ?? ''; } catch { return ''; } });
  if (!mods.length) return null;
  const active = mods.find(m => m.id === pin);
  return <div className="ac-mod-shelf">
    <select aria-label="Pinned mod" value={active?.id ?? ''} onChange={e => {
      setPin(e.target.value);
      try { localStorage.setItem(key,e.target.value); } catch { /* memory only */ }
    }}>
      <option value="">{active ? 'Unpin' : 'Mods'}</option>
      {mods.map(m => <option value={m.id} key={m.id}>{m.title}</option>)}
    </select>
    {active && <ModPanel key={JSON.stringify(active)} mod={active}/>}
  </div>;
}
