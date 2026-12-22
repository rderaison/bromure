// DEV / SHOT ONLY — the chat over the same fixtures as the Mac's offscreen
// renders, with no server: `?shot=chat-indicators[&scroll=0..1]`
// (ChatIndicatorsPreview, TranscriptIndicators.swift) and
// `?shot=switchboard[&thread=<key>]` (SwitchboardThreadsPreview). A stand-in
// host answers the transcript read and nothing else.
//
//   node scripts/shot.mjs out.png --dist .build-x --query 'shot=chat-indicators' --w 980 --h 792 --delay 1200

import React, { useEffect } from 'react';
import { HostCtxProvider } from '../../../app/hostContext';
import { MenuHost } from '../../../ui/kit';
import type { RemoteHost } from '../../../core/remote/host';
import type { AgentSession } from '../../../core/remote/types';
import { ChatView } from './ChatView';
import { ChatSeenStore } from './indicators';

type Line = Record<string, unknown>;
const iso = (now: number, t: number) => new Date(now + t * 1000).toISOString();
const user = (now: number, t: number, s: string): Line => ({ type: 'user', timestamp: iso(now, t), message: { role: 'user', content: s } });
const reply = (now: number, t: number, s: string): Line =>
  ({ type: 'assistant', timestamp: iso(now, t), message: { role: 'assistant', content: [{ type: 'text', text: s }] } });
const tool = (now: number, t: number, id: string, name: string, input: unknown): Line =>
  ({ type: 'assistant', timestamp: iso(now, t), message: { role: 'assistant', content: [{ type: 'tool_use', id, name, input }] } });

function indicatorsFixture(now: number): Line[] {
  const body = "The redirect loop comes from the session cookie being set on the wrong path, so the server never sees it on the way back.\n\n```swift\nlet cookie = HTTPCookie(properties: [.path: \"/\", .name: \"sid\"])\n```\n\nI'll change the path and add a test that follows the whole redirect chain.";
  const earlier = Array.from({ length: 10 }, (_, n) => {
    const at = -190_000 + n * 1_500;
    return [user(now, at, `Earlier question number ${n + 1} about the login page.`), reply(now, at + 60, body)];
  }).flat();
  const bash = (t: number, n: number) => tool(now, t, 't' + n, 'Bash', { command: 'swift test --filter Login' });
  return [
    ...earlier,
    user(now, -93_000, 'Why does the login page keep redirecting to itself?'),
    reply(now, -92_900, body),
    user(now, -90_000, 'Good. Do it, and check the admin login too.'),
    reply(now, -89_900, 'Done, both logins now share the same cookie setup. All 41 tests pass.'),
    user(now, -7_000, 'Now look at the logout flow. It feels slow.'),
    reply(now, -6_900, "Logout waits on a session sweep it doesn't need. I'll move that to the background."),
    user(now, -1_500, "Please fix it and update the docs while you're there. I'll be back in a bit."),
    bash(-1_200, 0), bash(-1_140, 1), bash(-1_080, 2),
    reply(now, -1_000, 'Logout is fixed: it now returns in 40 ms instead of 1.2 s.'),
    bash(-900, 9),
    reply(now, -600, '**Docs are updated too.** The session page now explains the sweep, and the changelog has an entry. Ready for your review.'),
  ];
}

function switchboardFixture(now: number): Line[] {
  const sb = (t: number, name: string, session: string) => tool(now, t, 't' + Math.trunc(t), `mcp__switchboard__${name}`, { session });
  return [
    user(now, -2_400, "What's going on across my sessions?"),
    reply(now, -2_380, 'Three are in flight, one needs you:\n\n• add-apple-pay needs you: it asks whether to store cards with Stripe or Adyen.\n\n• fix-login-redirect is working on the admin login, 4 of 6 tests pass.\n\n• nightly-docs finished, nothing to do.'),
    user(now, -1_900, 'Stripe. And tell fix-login-redirect to skip the SSO case for now.'),
    sb(-1_890, 'answer_question', 'add-apple-pay'),
    sb(-1_880, 'send_to_session', 'fix-login-redirect'),
    reply(now, -1_870, 'Done. add-apple-pay has Stripe, and fix-login-redirect will skip SSO.'),
    user(now, -1_200, '[Switchboard] “nightly-docs” finished its turn — call next_events.'),
    reply(now, -1_190, 'It rebuilt the API reference. Nothing needs you there.'),
    user(now, -700, '[Switchboard] “fix-login-redirect” finished its turn — call next_events.'),
    sb(-695, 'read_session', 'fix-login-redirect'),
    reply(now, -680, "All 6 tests pass with SSO skipped. It's ready for review on `wt/login-redirect`."),
    user(now, -300, '[Switchboard] “add-apple-pay” needs you — call next_events.'),
    sb(-295, 'pending_question', 'add-apple-pay'),
    reply(now, -280, 'It wants to know where to put the webhook secret:\n\n1. In the environment\n2. In the vault\n\nTell me: add-apple-pay 2'),
  ];
}

function b64utf8(s: string) {
  const b = new TextEncoder().encode(s);
  let o = '';
  for (let i = 0; i < b.length; i += 0x8000) o += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(o);
}

function fakeHost(sessions: AgentSession[], transcript: string, frozen = false): RemoteHost {
  const pid = sessions[0]?.profileID;
  const state = { agentSessions: sessions, vms: frozen ? [{ id: pid, guestUnresponsive: true }] : [], workspaces: [] };
  return {
    target: { id: 'shot', name: 'Shot' }, state,
    onState: () => () => {},
    request: async (_m: string, path: string) => path.endsWith('/transcript') ? { transcript: b64utf8(transcript) } : {},
    send: () => {}, refreshSoon: () => {},
    guestExec: () => Promise.reject(new Error('shot')), guestFileOp: () => Promise.reject(new Error('shot')),
  } as unknown as RemoteHost;
}

export function ChatShot({ which }: { which: string }) {
  const q = new URLSearchParams(location.search);
  const now = Date.now();
  const pid = 'shot-workspace';
  const board: AgentSession = { id: 'shot-' + which, profileID: pid, tool: 'claude', title: which === 'switchboard' ? 'Switchboard' : 'Fix the login redirect loop',
    windowIndex: 1, role: which === 'switchboard' ? 'switchboard' : undefined } as AgentSession;
  const others = ['Add Apple Pay', 'Fix login redirect', 'Nightly docs'].map((title, n) =>
    ({ id: 'shot-other-' + n, profileID: pid, tool: 'claude', title, windowIndex: n + 2, createdAt: new Date(now + (n - 9000) * 1000).toISOString() }) as AgentSession);
  const lines = which === 'switchboard' ? switchboardFixture(now) : indicatorsFixture(now);
  const host = fakeHost(which === 'switchboard' ? [board, ...others] : [board], lines.map(l => JSON.stringify(l)).join('\n') + '\n', q.get('frozen') === '1');
  if (which === 'chat-indicators') new ChatSeenStore().note(board.id, now - 1_400_000);
  // Scroll back as a user does, so the floating label shows as it would.
  useEffect(() => {
    const f = Number(q.get('scroll'));
    if (!(f > 0)) return;
    const t = setTimeout(async () => {
      const s = document.querySelector<HTMLElement>('.chat-scroll');
      if (!s) return;
      // As the Mac's scrollBack computes it: its scroll view runs under the
      // 32 pt title bar down to the divider (33 pt more than ours) and its
      // document keeps 16 pt of padding below the tail it follows.
      const top = () => Math.max(0, s.scrollHeight + 16 - (s.clientHeight + 33)) * (1 - f) + 32;
      const from = s.scrollTop;
      // The target is read at each step: rows still settling change it.
      for (let i = 1; i <= 10; i++) { s.scrollTop = from + (top() - from) * i / 10; await new Promise(r => setTimeout(r, 40)); }
    }, 1000);
    return () => clearTimeout(t);
  }, []); // eslint-disable-line react-hooks/exhaustive-deps
  const thread = q.get('thread');
  useEffect(() => {
    if (!thread) return;
    const t = setTimeout(() => {
      const chip = [...document.querySelectorAll<HTMLElement>('.sb-chip')].find(c => c.textContent?.toLowerCase().includes(thread.toLowerCase()));
      chip?.click();
    }, 500);
    return () => clearTimeout(t);
  }, [thread]);
  return (
    <HostCtxProvider host={host}><MenuHost>
      <div className="chat-shot" style={{ position: 'fixed', inset: 0, display: 'flex', flexDirection: 'column', background: 'var(--window-bg)' }}>
        <div style={{ height: 32, flexShrink: 0, background: 'var(--ac-canvas)' }} />
        <ChatView session={board} accent="var(--accent)" mode="fixture" />
      </div>
    </MenuHost></HostCtxProvider>
  );
}
