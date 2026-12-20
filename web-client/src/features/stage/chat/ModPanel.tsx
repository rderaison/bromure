import {ModDiagram} from './ModDiagram';
import {ModChart} from './ModChart';
import {electron,saveFile} from '../../../platform';
import {externalMod,modHash,shortcut} from '../../../app/modLink';
import {parseMod} from './mods';
import {ModReader,ModDownload,ModPreview} from './ModAssets';
import {createContext, useContext, useMemo, useState, useEffect} from 'react';
import {latestMods, type AgentMod} from './mods';
import type {TranscriptItem} from '../transcript/types';

export const ModSession = createContext('');
export function ModPanel({mod,dashboard=false}: {mod: AgentMod;dashboard?:boolean}) {
  const session = useContext(ModSession);
  const [filter, setFilter] = useState('');
  const [detailsOpen,setDetailsOpen] = useState(false);
  const [prompt, setPrompt] = useState('');
  const charts = !!mod.charts?.length;
  const details = !!(mod.rows.length || mod.media?.length || mod.files?.length);
  return <section className={'ac-mod mod-surface'+(charts && details?' split-mod':'')}>
    <header><strong title={mod.title}>{mod.title}</strong>
      {dashboard && mod.note && <button className="btn small mod-info" title={mod.note} aria-expanded={detailsOpen}
        onClick={()=>setDetailsOpen(!detailsOpen)}>Details</button>}{!dashboard && <small>Agent mod</small>}</header>
    <div className="mod-actions">{mod.actions?.map((a,i) => <button className="btn small" key={i} onClick={() => setPrompt(a.prompt)}>{a.label}</button>)}</div>
    {prompt && <div><p>{prompt}</p><button className="btn small" onClick={() => setPrompt('')}>Cancel</button>
      {session && <button className="btn small" onClick={() => {
        window.dispatchEvent(new CustomEvent('bromure:mod-draft', {detail: {session,prompt}}));
        setPrompt('');
      }}>Add to draft</button>}</div>}
    {mod.note && <p className={detailsOpen?'mod-note visible':'mod-note'}>{mod.note}</p>}
    {charts && <div className="mod-plots">
    {mod.charts?.map((plot,i)=>plot.kind==='gantt'||plot.kind==='sankey'
      ? <ModDiagram key={i} plot={plot}/> : <ModChart key={i} plot={plot} dashboard/>)}
    </div>}
    {details && <div className="mod-details">
    {mod.rows.length > 4 && <input placeholder="Filter rows" value={filter} onChange={e => setFilter(e.target.value)} />}
    {mod.rows.map((r,i) => (r.label+' '+r.value).toLowerCase().includes(filter.toLowerCase()) &&
      <div className="mod-metric" key={i}><div className="ac-mod-row"><span>{r.label}</span><span data-tone={r.tone}>{r.value}</span></div>
      {r.percent != null && <progress value={r.percent} max={100} aria-label={r.label}/>}</div>)}
    {mod.media?.map((item,i)=><ModPreview key={i+item.path} item={item}/>)}
    {mod.files?.map((item,i)=><ModDownload key={i+item.path} item={item}/>)}
    </div>}
  </section>;
}

export function ModShelf({items}: {items: TranscriptItem[]}) {
  const session = useContext(ModSession);
  const key = 'agent-mod.pin.' + session;
  const [expanded,setExpanded] = useState(false);
  const mods = useMemo(() => latestMods(items), [items]);
  const [pin, setPin] = useState(() => { try { return localStorage.getItem(key) ?? ''; } catch { return ''; } });
  if (!mods.length) return null;
  const active = mods.find(m => m.id === pin);
  return <div className={expanded ? "ac-mod-shelf expanded" : "ac-mod-shelf"}>
    <div className="mod-controls">
    <select aria-label="Pinned mod" value={active?.id ?? ''} onChange={e => {
      setPin(e.target.value);
      try { localStorage.setItem(key,e.target.value); } catch { /* memory only */ }
    }}>
      <option value="">{active ? 'Unpin' : 'Mods'}</option>
      {mods.map(m => <option value={m.id} key={m.id}>{m.title}</option>)}
    </select>
    {active && <>
      <button className="btn small" onClick={()=>setExpanded(!expanded)}>{expanded?'Shrink':'Expand'}</button>
      <ModLinks id={active.id} popout/>
    </>}
    </div>
    {active && <ModPanel key={JSON.stringify(active)} mod={active}/>}
  </div>;
}

function ModLinks({id,popout=false}:{id:string;popout?:boolean}) {
  const session = useContext(ModSession);
  const hash = modHash(location.hash,session,id);
  const [feedback,setFeedback] = useState('');
  if (!hash) return null;
  const url = electron ? externalMod(hash)! : new URL(hash,location.href).href;
  return <>
    {popout && <button className="btn small" onClick={()=>{
      if (electron) electron.openMod(hash);
      else window.open(url,'_blank','noopener');
    }}>Pop out</button>}
    <button className="btn small" onClick={async()=>{
      try { await navigator.clipboard.writeText(url); setFeedback('Copied'); }
      catch { setFeedback(url); }
    }}>Copy link</button>
    {electron && <button className="btn small" onClick={async()=>{
      try {
        const win = electron?.platform==='win32';
        await saveFile(id+(win?'.url':'.desktop'),shortcut(hash,win));
      } catch { setFeedback('Could not save shortcut'); }
    }}>Save shortcut…</button>}
    {feedback && <small style={{userSelect:'text'}}>{feedback}</small>}
  </>;
}

export function ModDashboard({id,items,loading,working,earlier}: {
  id:string;items:TranscriptItem[];loading:boolean;working:boolean;earlier?:()=>void;
}) {
  const session = useContext(ModSession);
  const reader = useContext(ModReader);
  const published = useMemo(()=>latestMods(items).find(m=>m.id===id),[items,id]);
  const [seconds,setSeconds] = useState(0);
  const [feed,setFeed] = useState<AgentMod>();
  const [status,setStatus] = useState('');
  const path = '/tmp/bromure-mod-'+session.toLowerCase()+'-'+id+'.json';
  const available = !!published;
  useEffect(()=>{
    setFeed(undefined);
    setStatus('');
    if (!reader || !seconds || !available) return;
    let cancelled = false, timer:number;
    async function tick() {
      try {
        const r = await reader!({op:'read',path,offset:0,length:65537});
        if (cancelled) return;
        if (r?.error || r?.size>65536 || r?.eof===false || r?.eof===0 || typeof r?.data!=='string') throw Error();
        const text = new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(r.data),c=>c.charCodeAt(0)));
        const next = parseMod('show_mod',text);
        if (!next || next.id!==id || next.media?.length || next.files?.length) throw Error();
        setFeed(next);
        setStatus('Read '+new Date().toLocaleTimeString());
      } catch { if(!cancelled) setStatus('Waiting for valid Mod JSON'); }
      if (!cancelled) timer=window.setTimeout(tick,seconds*1000);
    }
    void tick();
    return ()=>{cancelled=true; window.clearTimeout(timer);};
  },[reader,path,id,seconds,available]);
  const active = published && feed ? {...published, charts:feed.charts, rows:feed.rows, note:feed.note} : published;
  return <div className="mod-dashboard">
    <div className="mod-controls">
      <ModLinks id={id}/>
      {reader && active && <select aria-label="Auto-refresh" value={seconds} onChange={e=>setSeconds(Number(e.target.value))}>
        <option value={0}>Auto-refresh off</option>
        {[2,5,15,30,60].map(n=><option key={n} value={n}>Every {n}s</option>)}
      </select>}
      {working && <small>Working…</small>}
      <small>{status}</small>
      <button className="btn small" onClick={()=>{
        if(electron) electron.windowControl('fullscreen');
        else if(document.fullscreenElement) void document.exitFullscreen();
        else void document.documentElement.requestFullscreen();
      }}>Full screen</button>
    </div>
    {seconds>0 && reader && (!feed || status.startsWith('Waiting')) && <div className="mod-controls">
      <code style={{userSelect:'text'}}>{path}</code>
      <button className="btn small" onClick={()=>{
        const prompt = 'Set up auto-refresh for Mod '+id+'. Run a bounded script in this workspace for 30 minutes. Every 5 seconds atomically replace '+path+' with complete show_mod JSON under 64 KiB, same id and title, rows, charts and a timestamp in note, no actions/media/files. Use real data and no new packages. Explain how to stop or restart it.';
        window.dispatchEvent(new CustomEvent('bromure:mod-draft',{detail:{session,prompt}}));
      }}>Draft setup request</button>
    </div>}
    {active ? <ModPanel mod={active} dashboard/> : <p>{loading?'Loading conversation…':'Mod unavailable in the recent conversation.'}
      {earlier && <button className="btn small" onClick={earlier}>Load earlier conversation</button>}</p>}
  </div>;
}
