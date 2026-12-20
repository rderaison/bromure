import {useId, useState} from 'react';
import {flowLevels,type Gantt,type Sankey} from './mods';

const colors = ['#63edcc','#aaa4ff','#ffa951','#71d9fa','#fa82a5','#f3dc59'];
const color = (i:number)=>colors[i%colors.length];
const number = new Intl.NumberFormat(undefined,{maximumSignificantDigits:6});
const shorten = (s:string,max:number)=>s.length>max?s.slice(0,max-1)+'…':s;
const day = (s:string)=>Date.parse(s)/86400000;

export function ModDiagram({plot}:{plot:Sankey|Gantt}) {
  const [selected,setSelected] = useState(-1);
  const id = useId();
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
    const width = Math.max(690,(groups.length-1)*224+122);
    const height = Math.max(270,...groups.map(g=>g.length*68));
    const amount = (g:string[])=>g.reduce((v,name)=>v+sum.get(name)!,0);
    const scale = Math.min(...groups.map(g=>(height-48*g.length)/amount(g)));
    const nodes = new Map<string,{x:number;y:number;h:number;fill:string;left:number;right:number}>();
    groups.forEach((g,i)=>{
      const gap = (height-scale*amount(g))/g.length;
      let y=gap/2;
      for(const name of g) {
        const h=scale*sum.get(name)!;
        nodes.set(name,{x:i*(width-122)/(groups.length-1),y,h,fill:color(nodes.size),left:y,right:y});
        y+=h+gap;
      }
    });
    return <svg viewBox={`0 0 ${width} ${height}`} style={{minWidth:width*.84}}>
      {p.links.map((l,i)=>{
        const a=nodes.get(l.source)!,b=nodes.get(l.target)!;
        const x=a.x+122,mid=(x+b.x)/2,h=Math.max(1,l.value*scale);
        const y=a.right,t=b.left;
        a.right+=l.value*scale; b.left+=l.value*scale;
        const gradient=id+'-'+i;
        return <g key={i}>
          <defs><linearGradient id={gradient}><stop stopColor={a.fill}/><stop offset="1" stopColor={b.fill}/></linearGradient></defs>
          <path {...pick(i)} fill={`url(#${gradient})`} opacity={active<0?.58:active===i?1:.13}
            d={`M${x} ${y} C${mid} ${y} ${mid} ${t} ${b.x} ${t} v${h} C${mid} ${t+h} ${mid} ${y+h} ${x} ${y+h} Z`}>
            <title>{descriptions[i]}</title></path>
        </g>;
      })}
      {[...nodes].map(([name,n])=><g key={name} transform={`translate(${n.x+61},${n.y+n.h/2})`} textAnchor="middle">
        <title>{name}</title>
        <rect x={-60} y={-Math.max(n.h,42)/2} width={120} height={Math.max(n.h,42)} rx={8} stroke={n.fill} strokeOpacity=".6" fill={n.fill} fillOpacity=".13"/>
        <text fill="white" y={-3}>{shorten(name,16)}</text>
        <text fill={n.fill} y={13}>{shorten(number.format(sum.get(name)!)+' '+(p.unit??''),17)}</text>
      </g>)}
    </svg>;
  }
  function gantt(p:Gantt) {
    const starts=p.tasks.map(t=>day(t.start)),ends=p.tasks.map(t=>day(t.end)+1);
    const first=Math.min(...starts),last=Math.max(...ends),count=Math.min(5,last-first);
    const x=(d:number)=>162+(d-first)*570/(last-first),y=(i:number)=>54+i*44;
    const height=38+p.tasks.length*44;
    return <svg viewBox={`0 0 800 ${height}`} style={{minWidth:690}}>
      {Array.from({length:count+1},(_,i)=>{
        const d=first+Math.floor(i*(last-first)/count);
        return <g key={i}><text fill="#bbc6d7" x={x(d)} y={18} textAnchor="middle">{new Date(d*86400000).toISOString().slice(0,10)}</text>
          <path d={`M${x(d)} 28 V${height}`} stroke="white" opacity=".12"/></g>;
      })}
      {p.tasks.map((task,i)=>{
        const start=x(starts[i]),w=Math.max(1,x(ends[i])-start);
        return <g key={task.name} {...pick(i)} opacity={active<0||active===i?1:.52}>
          <title>{descriptions[i]}</title>
          <rect x={0} y={y(i)-20} width={800} height={40} fill="transparent"/>
          {task.dependsOn?.map(name=>{
            const prev=p.tasks.findIndex(t=>t.name===name),from=x(ends[prev]),mid=y(i)+(prev<i?-21:21);
            return <path key={name} d={`M${from} ${y(prev)} L${from+5} ${mid} H${start-8} V${y(i)} H${start} m-4 -4 l4 4 -4 4`} stroke="#b3c1d5" fill="none"/>;
          })}
          <text y={y(i)+4} fill="white">{shorten(task.name,20)}</text>
          <rect x={start} width={w} y={y(i)-11} height={22} rx={6} fill={color(i)} opacity=".25"/>
          <rect x={start} width={w*(task.progress??100)/100} y={y(i)-11} height={22} rx={6} fill={color(i)}/>
          {task.progress!=null && <text x={796} y={y(i)+4} textAnchor="end" fill="white">{task.progress}%</text>}
        </g>;
      })}
    </svg>;
  }
  return <section className="mod-diagram">
    <summary><strong>{plot.title}</strong><select aria-label={'Inspect '+plot.title} value={active} onChange={e=>setSelected(Number(e.target.value))}>
      <option value={-1}>{descriptions.length} {plot.kind==='sankey'?'flows':'tasks'}</option>
      {descriptions.map((s,i)=><option key={i} value={i}>{s}</option>)}
    </select></summary>
    {active>=0 && <output>{descriptions[active]}</output>}
    <div>{plot.kind==='sankey'?flows(plot):gantt(plot)}</div>
  </section>;
}
