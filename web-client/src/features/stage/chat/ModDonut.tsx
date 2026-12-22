import {useState} from 'react';
import {slices, type Plot} from './mods';
import {modColor} from './ModChart';

// Parts of a whole, as the Mac draws them (ModCharts.swift, ModDonut): a ring
// with the total inside, and the list that names each part beside it.

const number = new Intl.NumberFormat(undefined,{maximumFractionDigits:3});
const compact = new Intl.NumberFormat(undefined,{notation:'compact',maximumFractionDigits:1});
const share = (part:number) => new Intl.NumberFormat(undefined,{style:'percent',minimumFractionDigits:part>0&&part<.1?1:0,maximumFractionDigits:part>0&&part<.1?1:0}).format(part);

/** One part of the ring, from turn `a` to `b` (0…1). Its corners are the
 *  round joins of its own 2·c outline, so it's drawn c smaller all round. */
export function arc(a:number,b:number,inner=74,outer=95,c=3.5,gap=3.5):string {
  const at = (r:number,t:number) => { const w=t*2*Math.PI; return `${(100+r*Math.sin(w)).toFixed(2)} ${(100-r*Math.cos(w)).toFixed(2)}`; };
  const edge = (r:number) => { const d=Math.min((gap/2+c)/r/2/Math.PI,(b-a)/2-1e-4); return [a+d,b-d]; };
  const R=outer-c, r=inner+c, [A,B]=edge(R), [p,q]=edge(r);
  return `M${at(R,A)} A${R} ${R} 0 ${B-A>.5?1:0} 1 ${at(R,B)} L${at(r,q)} A${r} ${r} 0 ${q-p>.5?1:0} 0 ${at(r,p)} Z`;
}

export function ModDonut({plot}: {plot:Plot}) {
  const [over,setOver] = useState<number>();
  const parts = slices(plot) ?? [], total = parts.reduce((n,p)=>n+p.value,0);
  const at = over!=null && over<parts.length ? over : undefined;
  const color = (i:number) => parts[i].name==null ? 'var(--mod-neutral)' : modColor(i);
  let turn = 0;
  const shown = at==null ? total : parts[at].value;
  return <div className="mod-donut" onPointerLeave={()=>setOver(undefined)}>
    <div className="mod-ring">
      <svg viewBox="0 0 200 200" aria-hidden>
        {parts.map((p,i)=>{
          const from=turn; turn+=p.value/total;
          if (!p.value) return null;
          const look = {opacity:at==null||at===i?1:.3};
          return p.value===total
            ? <circle key={i} cx="100" cy="100" r="84.5" fill="none" stroke={color(i)} strokeWidth="21" onPointerEnter={()=>setOver(i)}/>
            : <path key={i} d={arc(from,turn)} fill={color(i)} stroke={color(i)} strokeWidth="7" strokeLinejoin="round" style={look} onPointerEnter={()=>setOver(i)}/>;
        })}
      </svg>
      <div><b>{(total<1e5?number:compact).format(shown)}</b><span>{at!=null ? parts[at].name??'Other' : plot.unit ?? 'Total'}</span></div>
    </div>
    <ul>{parts.map((p,i)=><li key={i} data-on={at===i||undefined} onPointerEnter={()=>setOver(i)}>
      <i style={{background:color(i)}}/><span>{p.name??'Other'}</span><em>{number.format(p.value)}</em><b>{share(p.value/total)}</b></li>)}</ul>
  </div>;
}
