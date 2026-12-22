import { deflateRawSync } from 'node:zlib';
import { expect, it, vi } from 'vitest';
import { controlRequest } from '../src/core/control/http';
import { ReceiveBuffer } from '../src/core/control/receive';
import { RemoteHost } from '../src/core/remote/host';
import { concat, fromUtf8, utf8 } from '../src/core/ssh/wire';

it('assembles a large response with logarithmic allocations and retains a partial next frame', () => {
  const rx = new ReceiveBuffer();
  const chunk = new Uint8Array(1024).fill(123);
  const buffers = new Set<ArrayBufferLike>();
  for (let i = 0; i < 1024; i++) buffers.add(rx.append(chunk).buffer);
  expect(buffers.size).toBeLessThanOrEqual(11);
  rx.consume(1024 * 1024 - 2);
  expect([...rx.append(new Uint8Array([1,2]))]).toEqual([123,123,1,2]);
});

it('requests compressed replies and rejects incomplete transfers', async () => {
  const body = deflateRawSync(JSON.stringify({text:'✓'.repeat(4096)}));
  const head = utf8('HTTP/1.1 200 OK\r\nX-Bromure-Gzip: 1\r\nContent-Length: '+body.length+'\r\n\r\n');
  let truncate = false, request = '';
  const channel: any = {
    close() {}, resume() {},
    write(bytes: Uint8Array) {
      request = fromUtf8(bytes);
      for (const byte of concat(head, truncate ? body.subarray(0,-1) : body)) channel.onData(Uint8Array.of(byte));
      channel.onEOF();
    }
  };
  const conn: any = {exec:async () => channel};
  const r = await controlRequest(conn,'GET','/state');
  expect(request).toContain('X-Bromure-Gzip: 1');
  expect(r.json.text).toHaveLength(4096);
  truncate = true;
  await expect(controlRequest(conn,'GET','/state')).rejects.toThrow(/connection lost/);
});

it('reads a fragmented compressed snapshot, a v1 delta and a v2 patch on one subscription', async () => {
  function frame(obj: object, flag: number) {
    const data = utf8(JSON.stringify(obj));
    const payload = flag & 1 ? deflateRawSync(data) : data;
    const header = new Uint8Array(5);
    new DataView(header.buffer).setUint32(0,payload.length+1);
    header[4] = flag;
    return concat(header,payload);
  }
  const host = new RemoteHost({name:'test'} as any,{} as any);
  let request = '';
  const stream: any = {
    resume(){}, pause(){}, close(){},
    write(data: Uint8Array) {
      request = fromUtf8(data);
      stream.onData(utf8('HTTP/1.1 200 OK\r\n\r\n'));
    }
  };
  const conn = {isOpen:true,exec: async () => stream,close(){stream.onClose()}};
  Object.assign(host,{conn});
  const running = (host as any).runPushStream(0);
  try {
    await new Promise(r=>setTimeout(r,0));
    expect(request).toContain('X-Bromure-Sync: 2');
    expect(request).toContain('X-Bromure-State-Delta: 1');
    const done = new Promise<void>(resolve=>host.onState(()=>{
      if (host.state?.generation===3) resolve();
    }));
    for (const byte of frame({generation:1,workspaces:[],vms:[]},1)) stream.onData(Uint8Array.of(byte));
    stream.onData(concat(frame({set:{generation:2,vms:[{cpu:7}]},unset:[]},2),
                         frame({generation:3,v:2,ops:[[['vms',0,'cpu'],9]]},3)));
    await done;
    expect(host.state).toEqual({generation:3,workspaces:[],vms:[{cpu:9}]});
  } finally {
    host.stop();
    await running;
  }
});

it('drops an invalid patch, polls immediately and rebuilds from the next whole snapshot', async () => {
  const host: any = new RemoteHost({name:'test'} as any, {} as any);
  const streams: any[] = [];
  let polls = 0;
  host.openStream = async () => {
    const ch: any = {resume() {}, close() { ch.onClose?.(); }};
    streams.push(ch);
    return ch;
  };
  host.request = async () => { polls++; return {generation:3,workspaces:[],vms:[]}; };
  function send(obj: object, delta = false) {
    const body = utf8(JSON.stringify(obj));
    const header = new Uint8Array(5);
    new DataView(header.buffer).setUint32(0, body.length+1);
    header[4] = delta ? 2 : 0;
    streams.at(-1).onData(concat(header,body));
  }
  const updates: number[] = [];
  host.onState(() => updates.push(host.state.generation));
  const running = host.runPushStream(0);
  try {
    await vi.waitFor(() => expect(streams[0]?.onData).toBeTypeOf('function'));
    send({generation:1, workspaces:[], vms:[{id:'a'}]});
    await vi.waitFor(() => expect(host.pushActive).toBe(true));
    send({generation:2, v:2, ops:[[['vms',0,'id'],'b'],[['vms',9,'id'],'c']]},true);
    await vi.waitFor(() => expect(polls).toBe(1));
    expect(host.pushActive).toBe(false);
    await vi.waitFor(() => expect(streams[1]?.onData).toBeTypeOf('function'), {timeout:2500});
    send({generation:4,workspaces:[],vms:[{id:'z'}]});
    await vi.waitFor(() => expect(updates).toEqual([1,3,4]));
    expect(host.state.vms).toEqual([{id:'z'}]);
  } finally {
    host.stop();
    streams.at(-1)?.close();
    await running;
  }
});
