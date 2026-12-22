// DEV / SHOT ONLY: a Mod's panel over the Mac gallery's samples (ModSamples,
// ModGallery.swift): `?shot=mod-<kind>[&wide=1]`, kind = line, area, bar,
// overview, donut, point, heatmap, table, sankey, gantt, widgets, list, negative.

import './chat.css';
import {ModPanel} from './ModPanel';
import {parseMod} from './mods';

const chart = (kind:string) => {
  if (kind==='sankey') return {title:'Where customers come from',kind,unit:'people',links:[
    ['Search','Signed up',420],['Referral','Signed up',260],['Ads','Signed up',180],['Ads','Left',140],
    ['Signed up','Trial',610],['Signed up','Left',250],['Trial','Paid',340],['Trial','Left',270],
  ].map(([source,target,value])=>({source,target,value}))};
  if (kind==='gantt') return {title:'Release plan',kind,tasks:[
    {name:'Design',start:'2027-03-01',end:'2027-03-08',progress:100},
    {name:'Server',start:'2027-03-06',end:'2027-03-19',progress:70,dependsOn:['Design']},
    {name:'Mac app',start:'2027-03-09',end:'2027-03-24',progress:45,dependsOn:['Design']},
    {name:'Testing',start:'2027-03-22',end:'2027-03-30',progress:10,dependsOn:['Server','Mac app']},
    {name:'Release',start:'2027-03-31',end:'2027-04-02',progress:0,dependsOn:['Testing']}]};
  const labels = Array.from({length:9},(_,i)=>'#'+(112+i));
  if (kind==='donut') return {title:'Hosts by system',kind,unit:'hosts',labels:['Ubuntu','Debian','RHEL','macOS','Windows'],series:[{name:'Hosts',values:[42,18,12,9,6]}]};
  if (kind==='negative') return {title:'Change in memory use',kind:'bar',unit:'MB',labels,series:[{name:'Change',values:[12,-8,4,-21,-3,9,-14,2,-6]}]};
  return {title:'Build time',kind,unit:'s',labels,series:[
    {name:'macOS',values:[61,48,52,58,43,47,36,34,28]},{name:'Linux',values:[36,33,38,32,30,33,27,24,19]}]};
};
const widgets = [
  {kind:'tabs',id:'view',options:['Severity','History','Details']},
  {kind:'heatmap',when:'view=Severity',label:'Incidents by OS version',color:'#DF673A',columns:['Low','Medium','High','Critical'],
   labels:['Ubuntu 22.04','Ubuntu 24.04','macOS 15.2','macOS 15.3'],values:[6,9,2,0,4,3,1,0,2,8,11,3,0,3,2,1]},
  {kind:'markdown',when:'view=Severity',text:'**Tip** · Select a cell for the exact count.'},
  {kind:'raster',when:'view=History',label:'Daily volume',columns:['M','T','W','T','F','S','S'],labels:['A','B','C'],
   values:[4,6,2,5,6,3,1,1,2,5,8,0,1,5,5,1,2,1,3,2,6]},
  {kind:'box',id:'filters',layout:'row',when:'view=Details'},
  {kind:'input',parent:'filters',id:'owner',label:'Team',value:'Platform'},
  {kind:'select',parent:'filters',id:'severity',label:'Severity',options:['Critical','High']},
  {kind:'text',when:'view=Details',text:'{{owner}} · {{severity}}',style:'heading'},
  {kind:'diff',when:'view=Details',text:'- 5 open\n+ 3 open'}];

const hours = Array.from({length:12},(_,i)=>(8+i)+':00');
const overview = {id:'fleet',title:'Fleet overview',note:'Sample data · Last 12 hours',
  rows:[{label:'Hosts online',value:'182',tone:'good'},{label:'Patched',value:'169 of 184',percent:92},
    {label:'Disk used',value:'7.4 TB',percent:78,tone:'warning'},{label:'Open alerts',value:'3',tone:'bad'}],
  charts:[
    {title:'Requests',kind:'area',unit:'k/min',labels:hours,series:[{name:'Requests',values:[18,24,31,29,36,42,39,47,52,49,58,64]}]},
    {title:'Hosts by system',kind:'donut',unit:'hosts',labels:['Ubuntu 24.04','Ubuntu 22.04','Debian 12','macOS 15','RHEL 9','Windows 11','Alpine','FreeBSD'],
     series:[{name:'Hosts',values:[68,41,29,18,13,8,4,3]}]},
    {title:'Alerts by severity',kind:'bar',labels:['Mon','Tue','Wed','Thu','Fri','Sat','Sun'],
     series:[{name:'Warning',values:[8,6,9,5,7,3,2]},{name:'Critical',values:[2,1,3,1,2,0,1]}]},
    {title:'Response time',kind:'line',unit:'ms',labels:hours,series:[{name:'p95',values:[210,198,240,225,190,182,205,176,168,172,159,151]},
      {name:'Median',values:[84,80,92,88,76,74,81,70,68,69,64,61]}]}],
  actions:[{label:'Explain alerts',prompt:'What caused the three open alerts?'}]};

export function ModShot({which}:{which:string}) {
  const kind = which.slice(4), wide = new URLSearchParams(location.search).get('wide')==='1';
  const rows = [{label:'Checks',value:'48 passed',tone:'good'},{label:'Release branch',value:'main'}];
  const payload = kind==='overview' ? overview : kind==='widgets' ? {id:'fleet-demo',title:'Incident explorer · Sample data',widgets}
    : {id:'builds',title:'Release checks · Run #120',charts:[chart(kind==='list'?'line':kind)],
      rows: kind!=='list' ? rows : [...rows,{label:'Coverage',value:'81%',percent:81},{label:'Disk',value:'93% used',tone:'warning',percent:93},
        {label:'Flaky tests',value:'3',tone:'bad'},{label:'Artifacts',value:'12'}],
      files:[{path:'/home/ubuntu/release/report.pdf',note:'Signed by the release job'}],
      actions:[{label:'Inspect retries',prompt:'Which tests needed a retry?'},{label:'Compare builds',prompt:'Compare the last two builds.'}]};
  const mod = parseMod('show_mod',JSON.stringify(payload));
  if (!mod) return <p>Not a mod: {kind}</p>;
  return <div style={{height:'100vh',overflow:'auto',background:'var(--ac-canvas)',color:'var(--label)',display:'flex'}}>
    {wide ? <div className="mod-dashboard"><ModPanel mod={mod} dashboard/></div>
      : <div className="chat-column" style={{width:'100%',padding:20,boxSizing:'border-box'}}><ModPanel mod={mod}/></div>}
  </div>;
}
