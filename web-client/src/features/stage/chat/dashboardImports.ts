import {useEffect,useRef,useState} from 'react';
import type {TranscriptItem} from '../transcript/types';
import {parseMod,type AgentMod} from './mods';

export function pluginSource(items:TranscriptItem[]) {
  for(let i=items.length-1;i>=0;i--) {
    const k=items[i].kind;
    if(k.t!=='toolUse') continue;
    if(parseMod(k.name,k.detail)) return;
    if(k.name!=='Write' && k.name!=='Edit') continue;
    const hit=/^(?:~|\/home\/ubuntu)\/\.claude\/dev-mods\/([a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12})\/([a-z0-9_-]{1,64})\/hooks\/register\.tsx$/i.exec(k.summary);
    if(hit)return {name:hit[2],path:'/home/ubuntu/.claude/dev-mods/'+hit[1]+'/'+hit[2]+'/hooks/register.tsx'};
  }
}

export async function convertDashboard(name:string,bytes:Uint8Array):Promise<AgentMod> {
  const html=/\.html?$/i.test(name);
  if(bytes.length>(html?4*1024*1024:512*1024))throw Error('Use HTML under 4 MiB or a dashboard source under 512 KiB.');
  const text=new TextDecoder('utf-8',{fatal:true}).decode(bytes);
  const id='import-'+crypto.randomUUID();
  if(html) {
    if(!/<[a-z!]/i.test(text)||text.includes('\0'))throw Error('Choose a valid HTML file.');
    return {id,title:name.replace(/\.html?$/i,'').slice(0,96)||'Dashboard',rows:[],
      localHTML:text,note:'Offline HTML preview · Scripts and external resources are disabled.'};
  }
  const {dashboardJSON}=await import('../../../../../Sources/AgentCoding/Resources/vega/claude-import.js');
  const panel=parseMod('show_mod',dashboardJSON(text,name,id));
  if(!panel)throw Error('This dashboard doesn’t fit the supported widget format. Try a smaller export.');
  return panel;
}

// Store local imports separately from the transcript. A pop-out can reopen
// its dashboard by session and id, without sending the file to the host.
function documents(scope:string,write?:{save:AgentMod}|{remove:string}):Promise<AgentMod[]> {
  return new Promise((resolve,reject)=>{
    const open=indexedDB.open('bromure-imported-mods',1);
    open.onupgradeneeded=()=>open.result.createObjectStore('panels');
    open.onerror=()=>reject(open.error);
    open.onsuccess=()=>{
      const db=open.result;
      const tx=db.transaction('panels',write?'readwrite':'readonly');
      const store=tx.objectStore('panels');
      if(write) {
        if('save' in write)store.put(write.save,[scope,write.save.id]);
        else store.delete([scope,write.remove]);
      }
      const list=store.getAll(IDBKeyRange.bound([scope,''],[scope,'\uffff']));
      tx.oncomplete=()=>resolve(list.result);
      tx.onabort=()=>reject(tx.error);
      db.close();
    };
  });
}

export function useImports(session:string) {
  const host=typeof location==='undefined'?undefined:/^#\/(?:host|peer)\/[A-Za-z0-9_-]+/.exec(location.hash)?.[0];
  const scope=(host??'local')+':'+session;
  const [loaded,setLoaded]=useState<{scope:string,panels:AgentMod[]}>();
  const generation=useRef(0);
  async function refresh(write?:{save:AgentMod}|{remove:string}) {
    const ticket=++generation.current;
    const panels=await documents(scope,write);
    if(ticket===generation.current)setLoaded({scope,panels});
  }
  useEffect(()=>{
    if(session && typeof indexedDB!=='undefined')void refresh().catch(()=>{});
    return ()=>{generation.current++};
  },[scope]);
  return {panels:loaded?.scope===scope?loaded.panels:[],
    save:(save:AgentMod)=>refresh({save}),remove:(remove:string)=>refresh({remove})};
}
