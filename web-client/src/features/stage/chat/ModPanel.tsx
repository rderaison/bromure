import {ModDiagram} from './ModDiagram';
import {ModChart} from './ModChart';
import {Spinner} from '../../../ui/kit';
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

export function ModDashboard({id,items,loading,working,earlier,chatToggle}: {
  chatToggle?: React.ReactNode;
  id:string;items:TranscriptItem[];loading:boolean;working:boolean;earlier?:()=>void;
}) {
  const session = useContext(ModSession);
  const reader = useContext(ModReader);
  const published = useMemo(()=>latestMods(items).find(m=>m.id===id),[items,id]);
  const [seconds,setSeconds] = useState(0);
  const [feed,setFeed] = useState<AgentMod>();
  const [status,setStatus] = useState('');
  const [issue,setIssue] = useState('');
  const [setup,setSetup] = useState(false);
  const path = '/tmp/bromure-mod-'+session.toLowerCase()+'-'+id+'.json';
  const available = !!published;
  useEffect(()=>{
    setFeed(undefined);
    setStatus(''); setIssue(''); setSetup(false);
    if (!reader || !seconds || !available) return;
    let cancelled = false, timer:number, first=true;
    async function tick() {
      let received=false;
      try {
        const r = await reader!({op:'read',path,offset:0,length:65537});
        if (cancelled) return;
        received = !r?.error && typeof r?.data==='string';
        if (r?.error || r?.size>65536 || r?.eof===false || r?.eof===0 || typeof r?.data!=='string') throw Error();
        const text = new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(r.data),c=>c.charCodeAt(0)));
        const next = parseMod('show_mod',text);
        if (!next || next.id!==id || next.media?.length || next.files?.length) throw Error();
        setFeed(next); setIssue(''); setSetup(false);
        setStatus('Read '+new Date().toLocaleTimeString());
      } catch {
        if(cancelled) return;
        setIssue(received ? 'Check the feed format. Use a show_mod object with ID “'+id+'”, rows, charts or a note, and no media or downloads.'
                          : 'No readable feed yet. The dashboard will keep showing the last available data.');
        if (first) setSetup(true);
      }
      first=false;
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
      {seconds>0 && reader && !feed && !issue && <Spinner size={14}/>}
      {issue && <button className="btn small" onClick={()=>setSetup(!setup)}>{feed?'Check feed…':'Set up refresh…'}</button>}
      <small>{status}</small>
      {chatToggle}
      <button className="btn small" onClick={()=>{
        if(electron) electron.windowControl('fullscreen');
        else if(document.fullscreenElement) void document.exitFullscreen();
        else void document.documentElement.requestFullscreen();
      }}>Full screen</button>
    </div>
    {seconds>0 && reader && setup && <aside className="dashboard-setup">
      <div className="mod-controls"><strong>{feed?'Check the feed':'Connect a data feed'}</strong>
        <Spinner size={14}/> Checking every {seconds}s
        <button className="btn small" aria-label="Close setup" onClick={()=>setSetup(false)}>✕</button>
      </div>
      <p>{issue}</p>
      <p>A workspace script can write updates here. Ask the agent to set it up, or use your own script.</p>
      <code style={{userSelect:'text'}}>{path}</code>
      <div className="mod-controls">
      <button className="btn small" onClick={()=>setSeconds(0)}>Turn off</button>
      <button className="btn small" onClick={()=>{
        setSetup(false);
        const prompt = 'Set up auto-refresh for Mod '+id+'. Run a bounded script in this workspace for 30 minutes. Every 5 seconds atomically replace '+path+' with complete show_mod JSON under 64 KiB, same id and title, rows, charts and a timestamp in note, no actions/media/files. Use real data and no new packages. Explain how to stop or restart it.';
        window.dispatchEvent(new CustomEvent('bromure:mod-draft',{detail:{session,prompt}}));
      }}>Draft setup request</button>
      </div>
    </aside>}
    {active ? <ModPanel mod={active} dashboard/> : <p>{loading?'Loading conversation…':'Mod unavailable in the recent conversation.'}
      {earlier && <button className="btn small" onClick={earlier}>Load earlier conversation</button>}</p>}
  </div>;
}
