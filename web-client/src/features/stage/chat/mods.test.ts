import {parseTranscript} from '../transcript/parse';
import {it,expect} from 'vitest';
import {latestMods,parseMod} from './mods';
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
