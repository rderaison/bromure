import {useImports,convertDashboard,pluginSource} from './dashboardImports';
import {ModDiagram} from './ModDiagram';
import {ModChart} from './ModChart';
import {ModDonut} from './ModDonut';
import {Spinner} from '../../../ui/kit';
import {SF} from '../../../ui/icons';
import {electron,saveFile,openExternal} from '../../../platform';
import {externalMod,modHash,shortcut} from '../../../app/modLink';
import {parseMod,heatmapTitle,matrix,type Plot} from './mods';
import {ModReader,ModDownload,ModPreview} from './ModAssets';
import {mountWidgets} from "../../../../../Sources/AgentCoding/Resources/vega/widget-kit.js";
import {useRef,createContext, useContext, useMemo, useState, useEffect} from 'react';
import {latestMods, type AgentMod} from './mods';
import type {TranscriptItem} from '../transcript/types';

function Widgets({widgets}: {widgets: NonNullable<AgentMod['widgets']>}) {
  const ref=useRef<HTMLDivElement>(null);
  useEffect(()=>{
    const root=ref.current!;
    const theme=matchMedia('(prefers-color-scheme: dark)');
    const draw=()=>mountWidgets(root,widgets,getComputedStyle(root).colorScheme==='dark'
      || (getComputedStyle(root).colorScheme!=='light' && theme.matches),
      url=>{ if(window.confirm('Open external link?\n'+url)) openExternal(url); });
    draw();
    const watch=new MutationObserver(draw);
    watch.observe(document.documentElement,{attributes:true,attributeFilter:['class','data-theme','style']});
    theme.addEventListener('change',draw);
    return ()=>{watch.disconnect();theme.removeEventListener('change',draw)};
  },[widgets]);
  return <div ref={ref} style={{gridColumn:'1 / -1', minWidth:0}}/>;
}

/** Whether a chart has no other to sit beside: charts pair up in order. */
export function alone(charts:{kind:string}[],at:number) {
  const broad=(i:number)=>charts[i].kind==='gantt'||charts[i].kind==='sankey';
  let first=at;
  while (first>0 && !broad(first-1)) first--;
  return (at-first)%2===0 && (at+1===charts.length || broad(at+1));
}

function PlotViews({plot,preferHeatmap,wide}:{plot:Plot;preferHeatmap:boolean;wide:boolean}) {
  const [selected,setSelected]=useState<'chart'|'table'|'heatmap'>();
  const view=selected??(plot.kind==='table'?'table':plot.kind==='heatmap'||preferHeatmap?'heatmap':'chart');
  const grid=useMemo(()=>view==='chart'?null:[matrix(plot,view)],[plot,view]);
  const bars=!['line','area','point'].includes(plot.kind);
  return <figure className={wide?'mod-card mod-wide':'mod-card'}>
    <figcaption className="mod-card-head"><strong>{plot.title}{grid && plot.unit?' · '+plot.unit:''}</strong>
      <span className="mod-switch">{([['chart','Chart',plot.kind==='donut'?'chart.pie':bars?'chart.bar':'chart.xyaxis.line'],['heatmap','Heat map','square.grid.3x3'],['table','Table','tablecells']] as const).map(([v,name,icon])=>
        <button key={v} aria-pressed={view===v} aria-label={name} title={name} onClick={()=>setSelected(v)}><SF name={icon} size={12}/></button>)}</span>
    </figcaption>
    {grid ? <Widgets widgets={grid}/> : plot.kind==='donut' ? <ModDonut plot={plot}/> : <ModChart plot={plot}/>}
  </figure>;
}

export const ModSession = createContext('');
const toneIcon = {good:'checkmark.circle.fill',warning:'exclamationmark.triangle.fill',bad:'xmark.octagon.fill'} as const;
function Metric({row:r,tile=false}:{row:AgentMod['rows'][number];tile?:boolean}) {
  const tone = r.tone && r.tone!=='normal' ? r.tone : undefined;
  if (tile) return <div className="mod-tile" data-tone={tone}>
    <div><span>{r.label}</span><b className={[...r.value].length>36?'long':undefined}>{r.value}</b></div>
    {r.percent != null ? <div className="mod-dial" role="progressbar" aria-label={r.label} aria-valuenow={r.percent} aria-valuemin={0} aria-valuemax={100}>
      <svg viewBox="0 0 42 42" aria-hidden><circle cx="21" cy="21" r="18.5"/>{r.percent>0 && <circle cx="21" cy="21" r="18.5" pathLength="100" strokeDasharray={r.percent+' 100'}/>}</svg>{r.percent}</div>
      : tone && <i className="mod-tone"><SF name={toneIcon[tone]} size={15}/></i>}
  </div>;
  return <div className="mod-metric" data-tone={tone}>
    <span>{r.label}</span>
    <b className={[...r.value].length>36?'long':undefined}>{r.value}</b>
    {tone && <SF name={toneIcon[tone]} size={14}/>}
    {r.percent != null && <div className="mod-meter" role="progressbar" aria-label={r.label} aria-valuenow={r.percent} aria-valuemin={0} aria-valuemax={100}>
      <i style={{width:r.percent+'%'}}/></div>}
  </div>;
}

export function ModPanel({mod,dashboard=false}: {mod: AgentMod;dashboard?:boolean}) {
  const session = useContext(ModSession);
  const [filter, setFilter] = useState('');
  const [detailsOpen,setDetailsOpen] = useState(false);
  const [prompt, setPrompt] = useState('');
  const charts = !!mod.charts?.length;
  const preferHeatmap = !!(mod.charts?.length===1 && 'series' in mod.charts[0] && !mod.widgets?.length
    && (heatmapTitle(mod.charts[0].title)||mod.media?.some(item=>heatmapTitle(item.title))));
  // A few figures lead, in a line; a long list, pictures and files go beside.
  const leads = mod.rows.length>0 && mod.rows.length<=4;
  const details = !!(mod.rows.length>4 || mod.media?.length || mod.files?.length);
  return <section className={'ac-mod'+(charts && details?' split-mod':'')}>
    <header><strong title={mod.title}>{mod.title}</strong>
      {dashboard && mod.note && <button className="btn small mod-info" title={mod.note} aria-expanded={detailsOpen}
        onClick={()=>setDetailsOpen(!detailsOpen)}>Details</button>}{!dashboard && <small>Agent mod</small>}</header>
    <div className="mod-actions">{mod.actions?.map((a,i) => <button className="btn small" key={i} onClick={() => setPrompt(a.prompt)}>{a.label}</button>)}</div>
    {prompt && <div className="mod-card mod-draft"><p>{prompt}</p><button className="btn small" onClick={() => setPrompt('')}>Cancel</button>
      {session && <button className="btn small primary" onClick={() => {
        window.dispatchEvent(new CustomEvent('bromure:mod-draft', {detail: {session,prompt}}));
        setPrompt('');
      }}>Add to draft</button>}</div>}
    {mod.note && <p className={detailsOpen?'mod-note visible':'mod-note'}>{mod.note}</p>}
    {leads && <div className="mod-tiles">{mod.rows.map((r,i)=><div className="mod-card" key={i}><Metric row={r} tile/></div>)}</div>}
    {mod.localHTML && <iframe sandbox="" referrerPolicy="no-referrer" title={mod.title}
      style={{border:0,width:'100%',height:dashboard?'calc(100vh - 120px)':'50vh',background:'white'}}
      srcDoc={`<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">`+mod.localHTML}/>}
    {!!mod.widgets?.length && <div className="mod-card"><Widgets key={mod.id} widgets={mod.widgets}/></div>}
    {charts && <div className="mod-plots">
    {mod.charts?.map((plot,i)=>plot.kind==='gantt'||plot.kind==='sankey'
      ? <ModDiagram key={i} plot={plot} tall={dashboard}/> : <PlotViews key={mod.id+i} plot={plot} preferHeatmap={preferHeatmap} wide={alone(mod.charts!,i)}/>)}
    </div>}
    {details && <div className="mod-details">
    {mod.rows.length > 4 && <div className="mod-card mod-list">
      <label><SF name="magnifyingglass" size={12}/><input placeholder="Filter metrics" value={filter} onChange={e => setFilter(e.target.value)} /></label>
      {mod.rows.map((r,i) => (r.label+' '+r.value).toLowerCase().includes(filter.toLowerCase()) && <Metric key={i} row={r}/>)}
    </div>}
    {mod.media?.map((item,i)=>preferHeatmap && heatmapTitle(item.title)
      ? <details key={i+item.path}><summary>Original image</summary><ModPreview item={item}/></details>
      : <ModPreview key={i+item.path} item={item}/>)}
    {mod.files?.map((item,i)=><ModDownload key={i+item.path} item={item}/>)}
    </div>}
  </section>;
}

const importable='.tsx,.jsx,.js,.ts,.json,.svg,.html,.htm';
export function ModShelf({items}: {items: TranscriptItem[]}) {
  const session = useContext(ModSession);
  const key = 'agent-mod.pin.' + session;
  const [expanded,setExpanded] = useState(false);
  const imports=useImports(session);
  const input=useRef<HTMLInputElement>(null);
  const reader=useContext(ModReader);
  const plugin=useMemo(()=>pluginSource(items),[items]);
  const [problem,setProblem]=useState('');
  const [busy,setBusy]=useState(false);
  const mods = useMemo(() => [...imports.panels,...latestMods(items).filter(m=>!imports.panels.some(p=>p.id===m.id))], [items,imports.panels]);
  const [pin, setPin] = useState(() => { try { return localStorage.getItem(key) ?? ''; } catch { return ''; } });
  async function importFile(file?:File) {
    setBusy(true);setProblem('');
    try {
      let bytes:Uint8Array, name:string;
      if(file){
        if(file.size>4*1024*1024)throw Error('Choose a file under 4 MiB.');
        name=file.name;
        bytes=new Uint8Array(await file.arrayBuffer());
      }else if(plugin && reader){
        const r=await reader({op:'read',path:plugin.path,offset:0,length:524289});
        if(!r?.data||r.error||r.eof===false||r.eof===0)throw Error('Couldn’t read hooks/register.tsx. Import a local copy instead.');
        bytes=Uint8Array.from(atob(r.data),c=>c.charCodeAt(0));
        name=plugin.name+'.tsx';
      }else return;
      const panel=await convertDashboard(name,bytes);
      await imports.save(panel);
      select(panel.id);
    }catch(e){setProblem(String(e).slice(0,320))}
    finally{setBusy(false)}
  }
  function chosen(e:React.ChangeEvent<HTMLInputElement>) {
    const file=e.target.files?.[0]; e.target.value=''; if(file)void importFile(file);
  }
  function select(id:string) {
    setPin(id);
    try{localStorage.setItem(key,id)}catch{/* memory only */}
  }
  const active = mods.find(m => m.id === pin);
  // The session's menu asks for a file: a chat with no Mod has no bar.
  useEffect(()=>{
    const ask=(e:Event)=>{ if((e as CustomEvent).detail===session) input.current?.click(); };
    window.addEventListener('bromure:import-dashboard',ask);
    return ()=>window.removeEventListener('bromure:import-dashboard',ask);
  },[session]);
  if (!mods.length && !busy && !problem && !(plugin && reader)) return <input type="file" hidden ref={input} accept={importable} onChange={chosen}/>;
  return <div className={expanded ? "ac-mod-shelf expanded" : "ac-mod-shelf"}>
    <div className="mod-controls">
    <input type="file" hidden ref={input} accept={importable} onChange={chosen}/>
    <select disabled={busy} aria-label="Pinned mod" value={active?.id ?? ''} onChange={e=>{
      const id=e.target.value;
      if(id===':import')input.current?.click();
      else select(id);
    }}>
      <option value="">{active ? 'Unpin' : 'Mods'}</option>
      {mods.map(m => <option value={m.id} key={m.id}>{m.title}</option>)}
      <option value=":import">Import Claude dashboard…</option>
    </select>
    {busy && <Spinner size={14}/>}
    {plugin && reader && !busy && <button className="btn small" onClick={()=>void importFile()}>Import {plugin.name}</button>}
    {problem && <small role="alert">{problem}</small>}
    {active && imports.panels.includes(active) && <button className="btn small" onClick={async()=>{
      if(!confirm('Remove this dashboard from this device?'))return;
      try{await imports.remove(active.id);select('')}catch(e){setProblem(String(e))}
    }}>Remove import</button>}
    {active && <>
      <button className="btn small" onClick={()=>setExpanded(!expanded)}>{expanded?'Shrink':'Expand'}</button>
      <ModLinks id={active.id} popout/>
    </>}
    </div>
    {active && <ModPanel key={active.localHTML ? active.id : JSON.stringify(active)} mod={active}/>}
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
  const {panels}=useImports(session);
  const published = useMemo(()=>panels.find(m=>m.id===id)??latestMods(items).find(m=>m.id===id),[items,id,panels]);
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
        if (!next || next.id!==id || next.media?.length || next.files?.length || next.widgets?.some(w=>["link","button","input","select","tabs"].includes(w.kind))) throw Error();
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
  const widgets = published?.widgets?.length ? published.widgets.map((widget, i)=>{
    const next=widget.id ? feed?.widgets?.find(w=>w.id===widget.id) : feed?.widgets?.[i];
    return next && next.kind===widget.kind ? {...widget, text:next.text, values:next.values, labels:next.labels, columns:next.columns} : widget;
  }) : feed?.widgets;
  const active = published && feed ? {...published, widgets, charts:feed.charts, rows:feed.rows, note:feed.note} : published;
  return <div className="mod-dashboard">
    <div className="mod-controls">
      <ModLinks id={id}/>
      {reader && active && !active.localHTML && <select aria-label="Auto-refresh" value={seconds} onChange={e=>setSeconds(Number(e.target.value))}>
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
