import {parseTranscript} from '../transcript/parse';
import {it,expect} from 'vitest';
import {latestMods,parseMod,matrix,heatmapTitle,slices} from './mods';
import {alone} from './ModPanel';
import {change} from './ModChart';
import {arc} from './ModDonut';
import type {TranscriptItem} from '../transcript/types';

const panel = {id:'build',title:'CI',rows:[{label:'unit',value:'passing',percent:90}]};
const call = (title:string): TranscriptItem => ({id:title,kind:{t:'toolUse',name:'display.show_mod',summary:'',detail:JSON.stringify({...panel,title})}});
it('shows the last valid version and ignores foreign tools',()=>{
  expect(latestMods([call('first'),call('second'),call('')])).toEqual([{...panel,title:'second'}]);
  expect(parseMod('foreign__show_mod',JSON.stringify(panel))).toBeNull();
});
it('bounds panel input',()=>{
  for(const patch of [{id:'../'}, {rows:[]}, {actions:[{}]}, {rows:Array(65).fill(panel.rows[0])},
      ...[-1,0.5,'5',true,101].map(percent=>({rows:[{...panel.rows[0],percent}]}))])
    expect(parseMod('show_mod',JSON.stringify({...panel,...patch}))).toBeNull();
});

it('renders OMP display writes with their actions',()=>{
  const mod = {...panel,actions:[{label:'Pull',prompt:'Update this checkout'}]};
  const call = {type:'toolCall',id:'m',name:'write',arguments:{
    path:'xd://mcp__display_show_mod',content:JSON.stringify(mod),
  }};
  const line = JSON.stringify({type:'message',message:{role:'assistant',content:[call]}});
  expect(latestMods(parseTranscript(line,'omp').items)).toEqual([mod]);
  expect(parseMod('mcp__other_show_mod',JSON.stringify(mod))).toBeNull();
});

it('replaces rich revisions, validates series shapes and supports graph-only panels',()=>{
  const chart={kind:'area',title:'Latency',unit:'ms',labels:['9','10'],series:[{name:'p95',values:[17,12]}]};
  const raw={id:'latency',title:'Live',charts:[chart]};
  const parse=(fields:object)=>parseMod('mcp__display_show_mod',JSON.stringify({...raw,...fields}));
  expect(parse({})?.rows).toEqual([]);
  expect(parse({note:'Ready',media:[{path:'/tmp/shot.png'},{path:'/tmp/demo.mp4'}],files:[{path:'/tmp/x.csv'}]})?.media).toHaveLength(2);
  for(const patch of [{labels:['9']},{labels:['9','9']},{kind:'html'}, {series:[{name:'x',values:[true,1]}]}])
    expect(parse({charts:[{...chart,...patch}]})).toBeNull();
  for(const path of ['../photo.png','/tmp/../a.jpg','https://host/a.jpg','//host/a.jpg','/tmp/page.html'])
    expect(parse({media:[{path}]})).toBeNull();
  expect(parse({files:[{path:'../x.zip'}]})).toBeNull();
  expect(parse({charts:[]})).toBeNull();
  const item=(title:string):TranscriptItem=>({id:title,kind:{t:'toolUse',name:'show_mod',summary:'',detail:JSON.stringify({...raw,title})}});
  expect(latestMods([item('old'),item('new')]).map(m=>m.title)).toEqual(['new']);
});

it('accepts weighted acyclic flows and rejects invalid graphs',()=>{
  const flow=(links:unknown[])=>parseMod('show_mod',JSON.stringify({...panel,charts:[{title:'Flow',kind:'sankey',links}]}));
  const link={source:'Design',target:'Build',value:2};
  expect(flow([link])).toBeTruthy();
  for(const links of [[],[link,{...link,source:'Build',target:'Design'}],[{...link,value:0}],
    Array.from({length:8},(_,i)=>({source:String(i),target:String(i+1),value:3}))]) expect(flow(links)).toBeNull();
});
it('checks Gantt dates, progress and dependencies',()=>{
  const schedule=(tasks:unknown[])=>parseMod('show_mod',JSON.stringify({...panel,charts:[{title:'Plan',kind:'gantt',tasks}]}));
  const task={name:'A',start:'2028-02-29',end:'2028-03-02',progress:50};
  const next={...task,name:'B',dependsOn:['A']};
  expect(schedule([task,next])).toBeTruthy();
  for(const tasks of [[task,task],[next],[{...task,dependsOn:['B']},next],[{...task,start:'2027-02-29'}],
    [{...task,progress:101}],[{...task,end:'2028-02-01'}]])expect(schedule(tasks)).toBeNull();
});

it('accepts widget-only panels and requires bounded, well-formed grids and controls',()=>{
  const parse = (...widgets:unknown[])=>parseMod('display.show_mod', JSON.stringify({id:'lab',title:'Lab',widgets}));
  const matrix={kind:'heatmap',columns:['Low','High'],labels:['Linux'],values:[2,1]};
  expect(parse({kind:'box',id:'group'},{...matrix,parent:'group'})?.widgets).toHaveLength(2);
  for(const w of [{...matrix,values:[2]}, {...matrix,parent:'absent'}, {kind:'script',text:'x'},
     {kind:'link',href:'file:///tmp/foo'},{kind:'tabs',id:'tab',options:[]}]) expect(parse(w)).toBeNull();
});

it('uses every series as a column without guessing cells from the image',()=>{
  const chart={title:'By OS',kind:'heatmap' as const,labels:['A','B'],series:[{name:'M',values:[1,2]},{name:'H',values:[3,4]}]};
  expect(parseMod('show_mod',JSON.stringify({...panel,charts:[chart]}))).toBeTruthy();
  expect(matrix(chart,'heatmap').values).toEqual([1,3,2,4]);
  expect(heatmapTitle('Heat map: Severity')).toBe(true);
  expect(heatmapTitle('Other image')).toBe(false);
});

it('reads a donut as at most six parts of a whole',()=>{
  const donut=(values:number[],n=1)=>({title:'Hosts',kind:'donut' as const,labels:values.map((_,i)=>'L'+i),
    series:Array.from({length:n},(_,i)=>({name:'S'+i,values}))});
  const ok=(c:unknown)=>!!parseMod('show_mod',JSON.stringify({...panel,charts:[c]}));
  expect(slices(donut([3,0,1,2,5,4]))?.map(s=>s.name)).toEqual(['L0','L1','L2','L3','L4','L5']);
  const many=slices(donut([1,9,2,8,3,7,6,5]))!;
  expect(many.map(s=>s.name)).toEqual(['L1','L3','L5','L6','L7',undefined]);
  expect(many[5].value).toBe(6);
  expect(ok(donut([1,2]))).toBe(true);
  expect([donut([2,-1]),donut([0,0]),donut([1,2],2)].some(ok)).toBe(false);
  expect(arc(0,1e-6)).not.toContain('NaN');
});

it('pairs charts up and says how far a trend moved',()=>{
  const wide=(...k:string[])=>k.map((_,i)=>alone(k.map(kind=>({kind})),i));
  expect(wide('line','donut','bar')).toEqual([false,false,true]);
  expect(wide('line','sankey','bar','donut').filter((_,i)=>i!==1)).toEqual([true,false,false]);
  expect(change(0,5)).toBeUndefined();
  expect(change(100,112)).toBe('↑ 12%');
  expect(change(-10,-12)).toBe('↓ 20%');
});
