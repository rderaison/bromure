import { describe, it, expect, vi } from 'vitest';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { PromptInbox, SETTLE_MS } from '../src/features/security/prompts/inbox';
import { PromptCards } from '../src/features/security/prompts/PromptCards';
import { RemoteHost } from '../src/core/remote/host';
import { ControlError } from '../src/core/control/http';

// The server asks every client each question (/state.pendingPrompts) and the
// first answer wins. The client showed one at a time, as a modal sheet that
// could swap for another under the pointer (the server's order isn't stable),
// took Return from the whole window, and dropped an answer that didn't arrive.

const compromise = (id: string, profileID = 'w1') =>
  ({ id, profileID, title: `Compromise ${id}`, message: 'm', buttons: ['Shut down', 'Block', 'Allow'] });

function setup(initial?: any[]) {
  let t = 10_000;
  const ls = new Set<() => void>();
  const request = vi.fn(async (..._a: any[]): Promise<any> => ({ ok: true }));
  const state = (prompts: any[]) => ({ workspaces: [{ id: 'w1', name: 'alpha' }, { id: 'w2', name: 'beta' }], pendingPrompts: prompts });
  const host: any = {
    state: initial ? state(initial) : null, target: { name: 'ark' },
    onState: (l: () => void) => { ls.add(l); return () => ls.delete(l); }, request, refreshSoon: vi.fn(),
  };
  const inbox = new PromptInbox(host, () => t);
  return { inbox, request, wait: (ms = SETTLE_MS) => { t += ms; }, ids: () => inbox.cards.map(c => c.id),
           push: (prompts: any[]) => { host.state = state(prompts); for (const l of ls) l(); } };
}

describe('the server\'s pending prompts', () => {
  it('shows every prompt at once, from every workspace, with all its buttons', () => {
    const s = setup();
    s.push([compromise('a'), compromise('b', 'w2')]);
    expect(s.inbox.cards.map(c => [c.id, c.workspace])).toEqual([['a', 'alpha'], ['b', 'beta']]);
    const html = renderToStaticMarkup(React.createElement(PromptCards, { cards: s.inbox.cards, onAnswer: () => {} }));
    expect(html.match(/<button[^>]*>[^<]*/g)?.map(b => b.replace(/.*>/, '')))
      .toEqual(['Shut down', 'Block', 'Allow', 'Shut down', 'Block', 'Allow']);
    expect(html).not.toContain('backdrop');
  });

  it('shows one already waiting when the client connects', () => {
    expect(setup([compromise('a')]).ids()).toEqual(['a']);
  });

  it('renders a long message whole', () => {
    const s = setup([{ ...compromise('a'), message: 'line\n'.repeat(2000) + 'END' }]);
    expect(renderToStaticMarkup(React.createElement(PromptCards, { cards: s.inbox.cards, onAnswer: () => {} }))).toContain('END');
  });

  it('keeps the cards in place when the server lists them in another order', () => {
    const s = setup([compromise('a'), compromise('b')]);
    const before = s.inbox.cards;
    s.push([compromise('b'), compromise('a')]);
    expect(s.inbox.cards).toBe(before);
    s.push([compromise('c'), compromise('b'), compromise('a')]);
    expect(s.ids()).toEqual(['a', 'b', 'c']);
  });

  it('closes a prompt when its id leaves /state, answering nothing', () => {
    const s = setup([compromise('a'), compromise('b')]);
    s.push([compromise('b')]);
    expect(s.ids()).toEqual(['b']);
    s.push([]);
    expect(s.ids()).toEqual([]);
    expect(s.request).not.toHaveBeenCalled();
  });

  it('sends the button chosen, once, and hides the card while the server still lists it', async () => {
    const s = setup([compromise('a/1')]);
    s.wait();
    await Promise.all([s.inbox.answer('a/1', 2), s.inbox.answer('a/1', 0)]);
    expect(s.request.mock.calls).toEqual([['POST', '/prompts/a%2F1/answer', { choice: 2 }]]);
    s.push([compromise('a/1')]);
    expect(s.ids()).toEqual([]);
  });

  it('is quiet when another client answered first', async () => {
    const s = setup([compromise('a')]);
    s.wait();
    s.request.mockRejectedValueOnce(new ControlError('request failed (HTTP 404)', 404));
    await s.inbox.answer('a', 1);
    expect(s.ids()).toEqual([]);
  });

  it('brings the prompt back when the answer didn\'t reach the server', async () => {
    const s = setup([compromise('a')]);
    s.wait();
    s.request.mockRejectedValueOnce(new Error('disconnected'));
    await s.inbox.answer('a', 1);
    expect(s.inbox.cards[0]).toMatchObject({ id: 'a', error: expect.stringContaining('Try again') });
    s.wait();
    await s.inbox.answer('a', 1);
    expect(s.ids()).toEqual([]);
  });

  it('ignores a click on a card that just slid into an answered one\'s place', async () => {
    const s = setup([compromise('a'), compromise('b')]);
    s.wait();
    s.push([compromise('b')]);
    await s.inbox.answer('b', 2);
    expect(s.request).not.toHaveBeenCalled();
    s.wait();
    await s.inbox.answer('b', 2);
    expect(s.request).toHaveBeenCalledTimes(1);
  });

  it('a slow GET /state doesn\'t bring back a prompt a push has removed', async () => {
    const host: any = new RemoteHost({ id: 'h', name: 'ark', username: 'u', dial: () => Promise.reject(new Error('no')) }, {} as any);
    let reply!: (s: any) => void;
    host.request = () => new Promise(r => { reply = r; });
    const frame = (o: any) => {
      const p = new TextEncoder().encode(JSON.stringify(o));
      const f = new Uint8Array(5 + p.length);
      new DataView(f.buffer).setUint32(0, p.length + 1);
      f.set(p, 5);
      return f;
    };
    const ch: any = { resume() {}, close() { ch.onClose?.(); } };
    host.openStream = async () => ch;
    const poll = host.pollOnce();
    host.runPushStream(host.streamGen);
    await vi.waitFor(() => expect(ch.onData).toBeTypeOf('function'));
    ch.onData(frame({ pendingPrompts: [] }));
    await vi.waitFor(() => expect(host.state).not.toBeNull());
    reply({ pendingPrompts: [compromise('a')] });
    await poll;
    expect(host.state.pendingPrompts).toEqual([]);
    host.stop();
  });
});
