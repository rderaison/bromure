import {useEffect, useId, useRef, useState} from 'react';
import type {Plot} from './mods';

// A Mod's chart, as the Mac draws it (ModCharts.swift, ModPlot): the same
// colours in the same order, 2.5 px smoothed lines, bars of at most 28 px, a
// hairline grid. The colours are chat.css's --mod-1…6, one set per appearance.

/** The i-th series' colour; past the sixth, a neutral one: never cycled. */
export const modColor = (i:number) => i<6 ? `var(--mod-${i+1})` : 'var(--mod-neutral)';

const format = new Intl.NumberFormat(undefined,{maximumSignificantDigits:5});
const plain = new Intl.NumberFormat(undefined,{maximumSignificantDigits:4});
const compact = new Intl.NumberFormat(undefined,{notation:'compact',maximumSignificantDigits:4});
const tick = (v:number) => (Math.abs(v)<10000?plain:compact).format(v);

/** Round values to put grid lines at, about four, covering lo…hi. */
export function niceTicks(lo:number,hi:number,count=3):number[] {
  if (lo===hi) { const pad = Math.max(1,Math.abs(lo)*0.1); lo -= pad; hi += pad; }
  const raw = (hi-lo)/count, size = 10**Math.floor(Math.log10(raw));
  const step = [1,2,2.5,5,10].map(m=>m*size).find(s=>s>=raw*0.999)!;
  const from = Math.floor(lo/step+1e-9), to = Math.ceil(hi/step-1e-9);
  return Array.from({length:to-from+1},(_,i)=>Number(((from+i)*step).toPrecision(12)));
}

/** A smooth path through the points that never goes past them (monotone
 *  cubic, as Swift Charts' .monotone). `p`: x strictly rising. */
export function smoothPath(p:[number,number][]):string {
  const n = p.length;
  if (!n) return '';
  const slope = p.slice(1).map((q,i)=>(q[1]-p[i][1])/(q[0]-p[i][0]));
  const tangent = p.map((_,i)=>{
    if (i===0) return slope[0]??0;
    if (i===n-1) return slope[n-2];
    const a=slope[i-1], b=slope[i];
    return a*b<=0 ? 0 : Math.sign(a)*Math.min(Math.abs(a+b)/2,3*Math.abs(a),3*Math.abs(b));
  });
  let d = `M${p[0][0]} ${p[0][1]}`;
  for (let i=1;i<n;i++) {
    const h=(p[i][0]-p[i-1][0])/3;
    d += ` C${p[i-1][0]+h} ${p[i-1][1]+tangent[i-1]*h} ${p[i][0]-h} ${p[i][1]-tangent[i]*h} ${p[i][0]} ${p[i][1]}`;
  }
  return d;
}

/** "↑ 12%", or nothing from zero, or when it isn't 0.1% yet. */
export function change(old:number,now:number) {
  const part = (now-old)/Math.abs(old);
  return old && Math.abs(part)>=.001 ? (part>0?'↑ ':'↓ ')+percent.format(Math.abs(part)) : undefined;
}
const percent = new Intl.NumberFormat(undefined,{style:'percent',maximumSignificantDigits:3});

export function ModChart({plot}: {plot:Plot}) {
  const [cursor,setCursor] = useState<number>();
  const [width,setWidth] = useState(560);
  const canvas = useRef<HTMLDivElement>(null);
  useEffect(()=>{
    const el = canvas.current;
    if (!el) return;
    const watch = new ResizeObserver(()=>{ if (el.clientWidth) setWidth(el.clientWidth); });
    watch.observe(el);
    return ()=>watch.disconnect();
  },[]);
  const n = plot.labels.length, k = plot.series.length, active = Math.min(cursor ?? n-1,n-1);
  const bars = plot.kind!=='line' && plot.kind!=='area' && plot.kind!=='point';
  const trend = plot.kind==='line' || plot.kind==='area', fade = useId();
  const values = plot.series.flatMap(s=>s.values);
  let lo = Math.min(...values), hi = Math.max(...values);
  // From zero, unless a line's values are all far from it.
  if (bars || plot.kind==='area' || (lo>0 && lo<hi*0.7) || (hi<0 && hi>lo*0.7)) { lo = Math.min(0,lo); hi = Math.max(0,hi); }
  const ticks = niceTicks(lo,hi), min = ticks[0], max = ticks[ticks.length-1];
  const x = (i:number) => (i+.5)*100/n;
  const y = (v:number) => 100*(max-v)/(max-min);
  const zero = y(Math.min(max,Math.max(min,0)));
  const step = Math.max(1,Math.ceil(n/Math.max(2,width/84)));
  const bar = `max(1px, min(28px, ${66/n/k}% - 3px))`;
  const description = [plot.labels[active],...plot.series.map(s=>s.name+' '+format.format(s.values[active])+' '+(plot.unit??''))].join(', ');
  return <div className="mod-chart">
    <div className="mod-legend">
      {plot.series.map((s,j)=><div key={j}>
        {(k>1 || s.name!==plot.title) && <span>{k>1 && <i style={{background:modColor(j)}}/>}{s.name}</span>}
        <b>{format.format(s.values[active])}{plot.unit && <small>{plot.unit}</small>}
          {trend && active>0 && change(s.values[active-1],s.values[active])
            && <em title={'Since '+plot.labels[active-1]}>{change(s.values[active-1],s.values[active])}</em>}</b>
      </div>)}
      <em>{plot.labels[active]}</em>
    </div>
    <div className="mod-chart-grid">
      <div className="mod-axis">{ticks.map(v=><span key={v} style={{top:y(v)+'%'}}>{tick(v)}</span>)}
        {/* Holds the column as wide as its widest number. */}
        {ticks.map(v=><b key={v}>{tick(v)}</b>)}</div>
      <div className="mod-canvas" ref={canvas} role="slider" tabIndex={0} aria-label={plot.title} aria-valuemin={1}
        aria-valuemax={n} aria-valuenow={active+1} aria-valuetext={description}
        onKeyDown={e=>{
          const to = {ArrowLeft:active-1,ArrowDown:active-1,ArrowRight:active+1,ArrowUp:active+1,Home:0,End:n-1}[e.key];
          if (to != null) { e.preventDefault(); setCursor(Math.max(0,Math.min(n-1,to))); }
        }}
        onPointerLeave={()=>setCursor(undefined)}
        onPointerMove={e=>{
          const r=e.currentTarget.getBoundingClientRect();
          if (r.width) setCursor(Math.max(0,Math.min(n-1,Math.floor((e.clientX-r.left)*n/r.width))));
        }}>
        {ticks.map(v=><hr key={v} className={v===0 && min<0?'zero':undefined} style={{top:y(v)+'%'}}/>)}
        {!bars && cursor!=null && <hr className="cursor" style={{left:x(active)+'%'}}/>}
        {bars && plot.series.map((s,j)=>s.values.map((v,i)=>
          <u key={j+'-'+i} className={v<0?'down':undefined} style={{
            background:`linear-gradient(to ${v<0?'top':'bottom'}, ${modColor(j)}, color-mix(in srgb, ${modColor(j)} 72%, transparent))`, opacity:cursor!=null && i!==active ? .35 : 1, width:bar,
            left:`calc(${x(i)}% + (${bar} + 3px) * ${j-(k-1)/2})`,
            top:Math.min(y(v),zero)+'%', height:Math.abs(y(v)-zero)+'%'}}/>))}
        {(plot.kind==='line'||plot.kind==='area') && <svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden>
          {plot.series.map((s,j)=>{
            const line = smoothPath(s.values.map((v,i)=>[x(i),y(v)]));
            return <g key={j} style={{color:modColor(j)}}>
              {(plot.kind==='area'||k<3) && <path d={`${line} L${x(n-1)} ${zero} L${x(0)} ${zero} Z`} fill={`url(#${fade}${j})`}/>}
              <linearGradient id={fade+j} x1="0" y1="0" x2="0" y2="100" gradientUnits="userSpaceOnUse">
                <stop offset={Math.max(0,Math.min(100,Math.min(...s.values.map(y))))+'%'} stopColor="currentColor" stopOpacity={plot.kind==='area'?(k===1?.34:.2):.13}/>
                <stop offset={zero+'%'} stopColor="currentColor" stopOpacity="0"/></linearGradient>
              <path d={line} fill="none" stroke="currentColor" strokeWidth="2.5" strokeLinecap="round" strokeLinejoin="round" vectorEffect="non-scaling-stroke"/>
            </g>;
          })}
        </svg>}
        {!bars && plot.series.map((s,j)=>s.values.map((v,i)=>(plot.kind==='point'||i===active) &&
          <i key={j+'-'+i} style={{left:x(i)+'%',top:y(v)+'%',background:modColor(j),
            opacity:plot.kind==='point' && cursor!=null && i!==active ? .35 : 1}}/>))}
      </div>
      <div className="mod-axis-x">{plot.labels.map((l,i)=>i%step===(n-1)%step
        && <span key={i} style={{left:x(i)+'%',maxWidth:Math.max(40,width*step/n-6)}}>{l}</span>)}</div>
    </div>
  </div>;
}
