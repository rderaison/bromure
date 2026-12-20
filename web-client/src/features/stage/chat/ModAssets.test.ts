import {expect,it} from 'vitest';
import {readModAsset} from './ModAssets';

it('reads media in order, recovering a deleted screenshot from the workspace copy',async()=>{
  const paths:unknown[]=[];
  const result:number[]=[];
  await readModAsset(async op=>{
    paths.push(op.path);
    if(op.path==='/tmp/a.png') return {error:'missing'};
    return op.offset===0 ? {data:'AQI=',size:3,eof:false} : {data:'Aw==',size:3,eof:true};
  },'/tmp/a.png',10,async bytes=>{result.push(...bytes);},()=>false);
  expect(result).toEqual([1,2,3]);
  expect(paths[1]).toMatch(/^\/home\/ubuntu\/\.bromure\/display\/[a-f0-9]{32}\.png$/);
  expect(paths[2]).toEqual(paths[1]);
});

it('rejects oversized files before passing any bytes to the view',async()=>{
  let wrote=false;
  await expect(readModAsset(async()=>({data:'AQI=',size:800,eof:false}),'/tmp/a.png',50,
    async()=>{wrote=true;},()=>false)).rejects.toThrow(/size/);
  expect(wrote).toBe(false);
});
