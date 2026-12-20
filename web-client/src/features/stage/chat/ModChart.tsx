import {useState,useId} from 'react';
import type {Plot} from './mods';

const standard = ['#3989ed','#de8a23','#159e97','#e15980','#985acc','#47a246'];
const format = new Intl.NumberFormat(undefined,{maximumSignificantDigits:5});
const axis = new Intl.NumberFormat(undefined,{notation:'compact',maximumSignificantDigits:3});

export function ModChart({plot,dashboard=false}: {plot:Plot;dashboard?:boolean}) {
  const gradient = useId();
  const palette = dashboard ? ['#63edcc','#aaa4ff','#ffa951','#71d9fa','#fa82a5','#f3dc59'] : standard;
  const [cursor,setCursor] = useState<number>();
  const n = plot.labels.length, active = Math.min(cursor ?? n-1,n-1);
  const values = plot.series.flatMap(s=>s.values);
  const zero = plot.kind === 'bar' || plot.kind === 'area';
  let min = Math.min(...values), max = Math.max(...values);
  if (zero) { min = Math.min(0,min); max = Math.max(0,max); }
  if (min === max) {
    const pad = Math.max(1,Math.abs(min)*0.1);
    min -= pad; max += pad;
  }
  const x = (i:number) => dashboard && plot.kind !== 'bar' && n>1
    ? i*100/(n-1) : (i+.5)*100/n;
  const y = (v:number) => 100*(max-v)/(max-min);
  const ticks = [max,min+(max-min)/2,min];
  const width = 78/n/plot.series.length;
  const description = [plot.labels[active],...plot.series.map(s=>s.name+' '+format.format(s.values[active])+' '+(plot.unit??''))].join(', ');
  return <figure className="mod-chart">
    <figcaption><strong>{plot.title}</strong><span className="secondary">{plot.labels[active]}</span></figcaption>
    <div className="mod-chart-grid">
      <div className="mod-axis">{ticks.map((v,i)=><span key={i}>{axis.format(v)}</span>)}</div>
      <div className="mod-canvas" role="slider" tabIndex={0} aria-label={plot.title} aria-valuemin={1}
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
        <svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden>
          {dashboard && <defs><linearGradient id={gradient} x2="0" y2="1">
            <stop stopColor={palette[0]} stopOpacity=".34"/><stop offset="1" stopColor={palette[0]} stopOpacity=".01"/>
          </linearGradient></defs>}
          {ticks.map((v,i)=><line key={i} x1="0" x2="100" y1={y(v)} y2={y(v)} stroke="currentColor" opacity=".14" vectorEffect="non-scaling-stroke"/>)}
          {zero && <line x1="0" x2="100" y1={y(0)} y2={y(0)} stroke="currentColor" opacity=".3" vectorEffect="non-scaling-stroke"/>}
          {plot.series.map((s,j)=>{
            const points = s.values.map((v,i)=>x(i)+','+y(v)).join(' ');
            return <g key={j} fill={palette[j]}>
              {plot.kind==='area' && <polygon points={x(0)+','+y(0)+' '+points+' '+x(n-1)+','+y(0)} fill={dashboard && plot.series.length===1 ? "url(#"+gradient+")" : palette[j]} opacity={dashboard && plot.series.length===1 ? 1 : .14}/>}
              {(plot.kind==='line'||plot.kind==='area') && <polyline points={points} fill="none" stroke={palette[j]} strokeWidth={dashboard?2.6:2} vectorEffect="non-scaling-stroke"/>}
              {plot.kind==='bar' && s.values.map((v,i)=><rect key={i} x={x(i)-39/n+j*width} y={Math.min(y(v),y(0))}
                width={width*.93} height={Math.abs(y(v)-y(0))} opacity={active===i?1:.72}/>)}
            </g>;
          })}
          <line x1={x(active)} x2={x(active)} y1="0" y2="100" stroke="currentColor" opacity=".26" vectorEffect="non-scaling-stroke"/>
        </svg>
        {plot.kind!=='bar' && plot.series.map((s,j)=>
          s.values.map((v,i)=> (plot.kind==='point'||i===active) &&
            <i key={j+'-'+i} style={{left:x(i)+'%',top:y(v)+'%',background:palette[j]}}/>))}
      </div>
      <div className="mod-axis-x"><span>{plot.labels[0]}</span>{n>1 && <span>{plot.labels[n-1]}</span>}</div>
    </div>
    <div className="mod-legend">{plot.series.map((s,j)=><span key={j}><i style={{background:palette[j]}}/>
      {s.name} <b>{format.format(s.values[active])} {plot.unit}</b></span>)}</div>
  </figure>;
}
