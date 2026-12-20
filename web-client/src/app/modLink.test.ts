import {expect,it} from 'vitest';
import {dashboardHash,externalMod,modRoute,modHash,shortcut} from './modLink';
it('round trips a host and peer without any credentials or commands',()=>{
  for(const base of ['#/host/abc-123','#/peer/dev_X']){
    const hash = modHash(base,'session-1','vm-pulse')!;
    expect(modRoute(hash)).toEqual({base,session:'session-1',id:'vm-pulse'});
    const url = externalMod(hash)!;
    expect(dashboardHash(url)).toBe(hash);
    expect(shortcut(hash,true)).toContain('URL='+url);
    expect(shortcut(hash,false)).toContain('Type=Link');
  }
});
it('rejects extra path components, malformed ids and query strings',()=>{
  for(const bad of ['foo?cmd=1','foo#x','foo/bar','..','%2f','x\nExec=test','a'.repeat(49),'']){
    expect(dashboardHash('bromure-client://mod/host/abc/mod/test/'+bad)).toBeNull();
  }
});
