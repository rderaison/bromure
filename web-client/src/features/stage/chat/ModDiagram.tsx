import {useEffect, useId, useRef, useState} from 'react';
import {modColor} from './ModChart';
import {flowLevels,type Gantt,type Sankey} from './mods';

const NODE = 8, LABEL = 118;
const shortDay = new Intl.DateTimeFormat(undefined,{month:'short',day:'numeric',timeZone:'UTC'});
const number = new Intl.NumberFormat(undefined,{maximumSignificantDigits:6});
const shorten = (s:string,max:number)=>s.length>max?s.slice(0,max-1)+'…':s;
const day = (s:string)=>Date.parse(s)/86400000;

export function ModDiagram({plot,tall=false}: {plot:Sankey|Gantt;tall?:boolean}) {
  const [selected,setSelected] = useState(-1);
  const id = 'md'+useId().replace(/:/g,'');
  const box = useRef<HTMLDivElement>(null);
  const [room,setRoom] = useState(620);
  useEffect(()=>{
    const el = box.current;
    if (!el) return;
    const watch = new ResizeObserver(()=>{ if (el.clientWidth) setRoom(el.clientWidth); });
    watch.observe(el);
    return ()=>watch.disconnect();
  },[]);
  const descriptions = plot.kind==='sankey'
    ? plot.links.map(l=>l.source+' → '+l.target+'   '+number.format(l.value)+' '+(plot.unit??''))
    : plot.tasks.map(t=>t.name+'   '+t.start+' – '+t.end+(t.progress!=null?'   '+t.progress+'%':'')
      +(t.dependsOn?.length?' · After '+t.dependsOn.join(', '):''));
  const active = selected < descriptions.length ? selected : -1;
  function pick(i:number) {
    return {role:'button',tabIndex:0,'aria-label':descriptions[i],
      onClick:()=>setSelected(active===i?-1:i),
      onKeyDown:(e:React.KeyboardEvent)=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();setSelected(active===i?-1:i);}}};
  }
  function flows(p:Sankey) {
    const depth = flowLevels(p.links)!;
    const groups = Array.from({length:Math.max(...depth.values())+1},()=>[] as string[]);
    const sum = new Map<string,number>();
    for(const [name,level] of depth) {
      groups[level].push(name);
      const total = (field:'source'|'target')=>p.links.reduce((v,l)=>v+(l[field]===name?l.value:0),0);
      sum.set(name,Math.max(total('source'),total('target')));
    }
    const width = Math.max(room,groups.length*146);
    const height = Math.max(tall?400:210,...groups.map(g=>g.length*68));
    const amount = (g:string[])=>g.reduce((v,name)=>v+sum.get(name)!,0);
    // Same pixels per unit across every column.
    const scale = Math.min(...groups.map(g=>(height-30*g.length)/amount(g)));
    const nodes = new Map<string,{x:number;y:number;h:number;fill:string;left:number;right:number}>();
    groups.forEach((g,i)=>{
      const gap = (height-scale*amount(g))/g.length;
      let y=gap/2;
      for(const name of g) {
        const h=scale*sum.get(name)!;
        // The last column's names are to its right too.
        nodes.set(name,{x:i*(width-NODE-LABEL)/(groups.length-1),y,h,fill:modColor(nodes.size),left:y,right:y});
        y+=h+gap;
      }
    });
    return <svg width={width} height={height} viewBox={`0 0 ${width} ${height}`}>
      {p.links.map((l,i)=>{
        const a=nodes.get(l.source)!,b=nodes.get(l.target)!;
        const x=a.x+NODE+2,to=b.x-2,mid=(x+to)/2,h=Math.max(1,l.value*scale);
        const y=a.right,t=b.left;
        a.right+=l.value*scale; b.left+=l.value*scale;
        const gradient=id+'-'+i;
        return <g key={i}>
          <defs><linearGradient id={gradient}><stop style={{stopColor:a.fill}}/><stop offset="1" style={{stopColor:b.fill}}/></linearGradient></defs>
          <path {...pick(i)} className="flow" fill={`url(#${gradient})`} style={{opacity:active<0?.24:active===i?.6:.08}}
            d={`M${x} ${y} C${mid} ${y} ${mid} ${t} ${to} ${t} v${h} C${mid} ${t+h} ${mid} ${y+h} ${x} ${y+h} Z`}>
            <title>{descriptions[i]}</title></path>
        </g>;
      })}
      {[...nodes].map(([name,n])=><g key={name} pointerEvents="none">
        <rect x={n.x} y={n.y} width={NODE} height={Math.max(2,n.h)} rx={3} style={{fill:n.fill}}/>
        <text x={n.x+NODE+8} y={n.y+n.h/2-2} className="name">{shorten(name,17)}<title>{name}</title></text>
        <text x={n.x+NODE+8} y={n.y+n.h/2+12}>{shorten(number.format(sum.get(name)!)+' '+(p.unit??''),18)}</text>
      </g>)}
    </svg>;
  }
  function gantt(p:Gantt) {
    const starts=p.tasks.map(t=>day(t.start)),ends=p.tasks.map(t=>day(t.end)+1);
    const width=Math.max(room,520),name=132,tail=46,row=38,top=28;
    const first=Math.min(...starts),last=Math.max(...ends);
    const count=Math.max(1,Math.min(last-first,Math.floor((width-name-tail)/96)));
    const x=(d:number)=>name+14+(d-first)*(width-name-tail-14)/(last-first),y=(i:number)=>top+(i+.5)*row;
    const height=top+p.tasks.length*row+2;
    return <svg width={width} height={height} viewBox={`0 0 ${width} ${height}`}>
      {Array.from({length:count+1},(_,i)=>{
        const d=first+Math.floor(i*(last-first)/count);
        return <g key={i}><text x={x(d)} y={12} textAnchor="middle">{shortDay.format(d*86400000)}</text>
          <path d={`M${x(d)} ${top-4} V${height}`} className="rule"/></g>;
      })}
      {p.tasks.map((task,i)=>{
        const start=x(starts[i]),w=Math.max(4,x(ends[i])-start-2),clip=id+'-t'+i;
        return <g key={task.name} {...pick(i)} opacity={active<0||active===i?1:.35}>
          <title>{descriptions[i]}</title>
          <rect x={0} y={y(i)-row/2} width={width} height={row} fill="transparent"/>
          {task.dependsOn?.map(dep=>{
            const prev=p.tasks.findIndex(t=>t.name===dep),from=x(ends[prev])-2,down=prev<i;
            const mid=y(i)+(down?-row/2:row/2),out=from+7,into=start-9,a=down?4:-4;
            const across=Math.sign(into-out)*Math.min(4,Math.abs(into-out)/2);
            return <path key={dep} className="dep" d={`M${from} ${y(prev)} H${out-4} Q${out} ${y(prev)} ${out} ${y(prev)+a} V${mid-a}`
              +` Q${out} ${mid} ${out+across} ${mid} H${into-across} Q${into} ${mid} ${into} ${mid+a} V${y(i)-a} Q${into} ${y(i)} ${into+4} ${y(i)}`
              +` H${start-2} m-3 -3 l3 3 -3 3`}/>;
          })}
          <text y={y(i)+4} className="name">{shorten(task.name,20)}</text>
          <clipPath id={clip}><rect x={start} width={w} y={y(i)-8} height={16} rx={5}/></clipPath>
          <g clipPath={`url(#${clip})`} style={{fill:modColor(0)}}>
            <rect x={start} width={w} y={y(i)-8} height={16} opacity=".2"/>
            <rect x={start} width={w*(task.progress??100)/100} y={y(i)-8} height={16}/>
          </g>
          {task.progress!=null && <text x={width} y={y(i)+4} textAnchor="end">{task.progress}%</text>}
        </g>;
      })}
    </svg>;
  }
  return <section className="mod-card mod-diagram">
    <div className="mod-card-head"><strong>{plot.title}</strong><select aria-label={'Inspect '+plot.title} value={active} onChange={e=>setSelected(Number(e.target.value))}>
      <option value={-1}>{descriptions.length} {plot.kind==='sankey'?'flows':'tasks'}</option>
      {descriptions.map((s,i)=><option key={i} value={i}>{s}</option>)}
    </select></div>
    {active>=0 && <output>{descriptions[active]}</output>}
    <div className="mod-diagram-body" ref={box}>{plot.kind==='sankey'?flows(plot):gantt(plot)}</div>
  </section>;
}
