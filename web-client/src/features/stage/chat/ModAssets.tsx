import {createContext, useContext, useEffect, useState} from 'react';
import {chunkedDownload, chunkFromReply} from '../../../core/remote/chunkedDownload';
import {openSaveSink, type SaveSink} from '../../../platform';
import {b64ToBytes} from '../../machines/util';
import {SF} from '../../../ui/icons';
import type {ModMedia, ModFile} from './mods';

type ReadOp = (op:Record<string,unknown>)=>Promise<any>;
export const ModReader = createContext<ReadOp|null>(null);

async function keptPath(path:string) {
  const bytes = await crypto.subtle.digest('SHA-256',new TextEncoder().encode(path));
  const hash = Array.from(new Uint8Array(bytes,0,16),b=>b.toString(16).padStart(2,'0')).join('');
  return '/home/ubuntu/.bromure/display/'+hash+(path.match(/\.[^./]*$/)?.[0]?.toLowerCase()??'');
}

// Read only from the workspace behind this chat, using the existing file service.
// An agent may have cleaned up a temporary screenshot after publishing it.
export async function readModAsset(op:ReadOp, path:string, cap:number,
    write:(chunk:Uint8Array)=>Promise<void>, cancelled:()=>boolean) {
  let source = path, received = 0;
  const read = (offset:number,length:number) => op({op:'read',path:source,offset,length});
  await chunkedDownload({
    chunk: 6*1024*1024, cancelled,
    read:async (offset,length)=>{
      let r = await read(offset,length);
      if (offset===0 && r?.error && !cancelled()) {
        source = await keptPath(path);
        r = await read(offset,length);
      }
      if (r?.error) throw new Error('File unavailable. Check that the workspace is running.');
      const c = chunkFromReply(r,b64ToBytes);
      if ((c.size??0)>cap) throw new Error('File exceeds the size limit.');
      return c;
    },
    write:async chunk=>{
      received+=chunk.length;
      if(received>cap) throw new Error('File exceeds the size limit.');
      await write(chunk);
    },
  });
}

const video = /\.(mp4|m4v|mov)$/i;
export function ModPreview({item}:{item:ModMedia}) {
  const read = useContext(ModReader);
  const isVideo = video.test(item.path);
  const [load,setLoad] = useState(!isVideo);
  const [url,setURL] = useState('');
  const [error,setError] = useState('');
  useEffect(()=>{
    if (!read || !load) return;
    let closed=false, objectURL='';
    const chunks:BlobPart[]=[];
    setError(''); setURL('');
    readModAsset(read,item.path,(isVideo?500:25)*1024*1024,async c=>{chunks.push(c as BlobPart);},()=>closed)
      .then(()=>{
        if (closed) return;
        const ext = item.path.split('.').pop()!.toLowerCase();
        const type = isVideo ? (ext==='mov'?'video/quicktime':'video/mp4') :
          'image/'+(ext==='jpg'?'jpeg':ext==='tif'?'tiff':ext);
        objectURL=URL.createObjectURL(new Blob(chunks,{type}));
        setURL(objectURL);
      }).catch(e=>{if(!closed)setError(e.message);});
    return ()=>{closed=true; if(objectURL)URL.revokeObjectURL(objectURL);};
  },[read,item.path,load,isVideo]);
  const title = item.title ?? item.path.split('/').pop();
  const failed = ()=>setError('This client could not decode the media.');
  return <figure className="mod-card mod-media">
    <figcaption>{title}</figcaption>
    {!read ? 'Open this session to view its media.' :
      error ? <span role="status">{error}</span> :
      !load ? <button className="btn small" onClick={()=>setLoad(true)}>Load video</button> :
      !url ? 'Loading…' :
      isVideo ? <video controls playsInline src={url} onError={failed}/> :
      <img src={url} alt={item.caption??title} onError={failed}/>}
    {item.caption && <small>{item.caption}</small>}
  </figure>;
}

export function ModDownload({item}:{item:ModFile}) {
  const read = useContext(ModReader);
  const [status,setStatus]=useState('');
  const name=item.path.split('/').pop()!;
  async function save() {
    if (!read) return;
    let sink:SaveSink|null=null;
    setStatus('Saving…');
    try {
      sink=await openSaveSink(name);
      if (!sink) { setStatus(''); return; }
      const dest=sink;
      await readModAsset(read,item.path,16*1024**3,c=>dest.write(c),()=>false);
      await dest.close();
      setStatus('Saved');
    } catch(e:any) {
      await sink?.abort().catch(()=>{});
      setStatus(e.message || 'Save failed');
    }
  }
  return <div className="mod-card mod-file"><SF name="doc" size={20}/>
    <div><strong title={item.path}>{name}</strong>{(status || item.note) && <small role="status">{status || item.note}</small>}</div>
    <button className="btn small" disabled={!read || status==='Saving…'} aria-label={'Save '+name} onClick={save}>Save</button></div>;
}
