import { describe, expect, it } from 'vitest';
import { mergeState } from '../src/core/remote/statePatch';

describe('Sync 2', () => {
  const base = {vms:[{id:'a',cpu:1},{id:'b',cpu:5}],tasks:{rows:[1,2,3]},gone:true};
  it('preserves untouched rows and handles nested inserts, removals and null', () => {
    const next = mergeState(base, {v:2, generation:7, ops:[
      [['vms',1,'cpu'],3], [['tasks','rows'],3,1,2,[null,9]], [['gone']], [['new'],null],
    ]});
    expect(next).toEqual({generation:7,vms:[{id:'a',cpu:1},{id:'b',cpu:3}],tasks:{rows:[1,null,9]},new:null});
    expect(next.vms[0]).toBe(base.vms[0]);
    expect(base.vms[1].cpu).toBe(5);
  });
  it('accepts ordinary section deltas on this stream', () => {
    expect(mergeState(base,{set:{tasks:null},unset:['vms']})).toEqual({tasks:null,gone:true});
  });
  it('rejects invalid frames without touching the previous base', () => {
    for (const op of [[['vms',-1],5],[['vms'],8,0,1,[]],[['vms'],2,1,2,[]],[['vms',0]], [[],null],
        [['__proto__','value'],1], [['vms',true],0]]) {
      expect(()=>mergeState(base,{v:2,ops:[[['gone']],op]})).toThrow();
      expect(base.gone).toBe(true);
    }
  });
});
