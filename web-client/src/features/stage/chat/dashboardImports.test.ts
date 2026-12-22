import {expect,it} from 'vitest';
import {convertDashboard,pluginSource} from './dashboardImports';
import {parseMod} from './mods';
const file=(name:string,source:string)=>convertDashboard(name,new TextEncoder().encode(source));

it('reads a Claude Code pane without executing hooks',async()=>{
  const panel=await file('agents.tsx',`
    throw Error("do not execute");
    const cells=[[1,2],[3,4]];
    function draw(){return <Box><Text bold>Online</Text><Raster columns={2} values={cells}/><Progress value={0.7}/></Box>}`);
  expect(panel.widgets?.map(w=>w.kind)).toEqual(['box','text','raster']);
  expect(panel.widgets?.[2].values).toEqual([1,2,3,4]);
  expect(panel.rows[0].percent).toBe(70);
  await expect(file('empty.tsx','export default () => <Text>{run()}</Text>')).rejects.toThrow();
});
it('keeps imports separate from transcript privileges',async()=>{
  const html=await file('view.html','<p>Report</p>');
  expect(html.localHTML).toContain('Report');
  expect(parseMod('show_mod',JSON.stringify(html))?.localHTML).toBeUndefined();
  const mod=await file('chart.json','{"widgets":[{"kind":"text","text":"ok"}]}');
  expect(mod.id.startsWith('import-')).toBe(true);
  expect((await file('view.svg','<svg></svg>')).widgets?.[0].kind).toBe('svg');
  await expect(file('bad.json','{"note":"hi","files":[{"path":"/tmp/x"}]}')).rejects.toThrow();
});
it('recognizes only the expected guest path',()=>{
  const source=(name:string)=>pluginSource([{id:'a',kind:{t:'toolUse',name:'Write',detail:'',
    summary:'~/.claude/dev-mods/00000000-0000-0000-0000-000000000001/'+name+'/hooks/register.tsx'}}]);
  expect(source('fleet')?.path).toMatch(/^\/home\/ubuntu\//);
  expect(source('..')).toBeUndefined();
});
