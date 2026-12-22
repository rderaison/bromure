// The window's mirror as the inbox's source — a port of RemoteInboxHost
// (DecisionInbox+Remote.swift): the server's sessions, tasks and pending
// prompts as this client mirrors them, answered over the tunnel. The
// screen is read and keys pressed with the same guarded tmux the server's
// own inbox uses (SessionScreenOps in Switchboard.swift), run in the guest.

import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import type { AgentSession, RemoteState } from '../../core/remote/types';
import { buildListModel, bucket as sessionBucket, hasEnded } from '../sidebar/model';
import { tasksOf, type CodingTask } from '../boards/model';
import { fetchSessionTranscript } from '../stage/chat/model';
import { parseTranscript, rewriteSharePaths } from '../stage/transcript/parse';
import { answerKeysCommand, confirmPayload, textPayload, PICKER_FOOTER, paneTargetChat, prelude, refusalIn, type PaneTarget } from '../stage/transcript/guestCommands';
import type { TranscriptItem } from '../stage/transcript/types';
import { promptInbox } from '../security/prompts/inbox';
import { InboxError, type DecisionConsent, type DecisionInboxHost, type SessionBucket } from './model';

/** Named keys a session's tab may be sent (SwitchboardKeys.allowed). */
const ALLOWED_KEYS = new Set([
  'Enter', 'Escape', 'Tab', 'BTab', 'Space', 'BSpace', 'Up', 'Down', 'Left', 'Right',
  'C-c', 'y', 'n', 'a', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9',
]);

const GONE = 'The connection to that Mac is gone.';

/** A session's tab index, only when it's a plain non-negative integer: it
 *  goes into guest shell commands (the Mac decodes it as an Int). */
export function tabIndex(s: AgentSession): number | null {
  const w = s.windowIndex as unknown;
  return typeof w === 'number' && Number.isInteger(w) && w >= 0 ? w : null;
}

/** Parsed once per change (size + last 4 KB), for the last 12 sessions. */
class ParsedTranscriptMemo {
  private cache = new Map<string, { key: string; items: TranscriptItem[] }>();
  items(id: string, text: string, agent?: string): TranscriptItem[] {
    const key = text.length + ':' + text.slice(-4096);
    const hit = this.cache.get(id);
    if (hit && hit.key === key) { this.cache.delete(id); this.cache.set(id, hit); return hit.items; }
    const items = rewriteSharePaths(parseTranscript(text, agent).items, {});
    this.cache.set(id, { key, items });
    while (this.cache.size > 12) this.cache.delete(this.cache.keys().next().value as string);
    return items;
  }
}

/** The server's pending prompts as inbox consents (a09968cfa's fields). */
export function consentsOf(st: RemoteState | null | undefined, answered: (id: string) => boolean): DecisionConsent[] {
  const out: DecisionConsent[] = [];
  for (const p of Array.isArray(st?.pendingPrompts) ? st!.pendingPrompts! : []) {
    if (typeof p?.id !== 'string' || !p.id || answered(p.id)) continue;
    const buttons: string[] = Array.isArray(p.buttons) && p.buttons.length ? p.buttons.map(String) : ['OK'];
    const fallback = typeof p.fallback === 'number' && p.fallback >= 0 && p.fallback < buttons.length ? p.fallback : undefined;
    const asked = typeof p.askedAt === 'number' && p.askedAt > 0 ? p.askedAt * 1000 : Date.now();
    const deadline = typeof p.deadline === 'number' && p.deadline > 0 ? p.deadline * 1000 : undefined;
    out.push({
      id: p.id, profileID: typeof p.profileID === 'string' && p.profileID ? p.profileID : undefined,
      title: typeof p.title === 'string' && p.title ? p.title : 'Bromure', message: typeof p.message === 'string' ? p.message : '',
      choices: buttons, denyIndex: fallback, deadline, askedAt: asked,
    });
  }
  return out;
}

export class RemoteInboxHost implements DecisionInboxHost {
  private parsed = new ParsedTranscriptMemo();
  /** Prompts answered from here, kept out until the host drops them. */
  private answeredPrompts = new Set<string>();

  constructor(private host: RemoteHost, private ui: { openChat(id: string): void; openTask(id: string): void }) {}

  private get st() { return this.host.state as RemoteState | null; }

  sessions(): AgentSession[] { return this.st?.agentSessions ?? []; }

  bucket(s: AgentSession): SessionBucket { return sessionBucket(s, buildListModel(this.st)) as SessionBucket; }

  workspaceName(profileID: string): string { return this.st?.workspaces?.find(w => w.id === profileID)?.name ?? ''; }

  tasks(): CodingTask[] { return tasksOf(this.st); }

  consents(): DecisionConsent[] {
    const live = new Set((this.st?.pendingPrompts ?? []).map((p: any) => p?.id));
    for (const id of [...this.answeredPrompts]) if (!live.has(id)) this.answeredPrompts.delete(id);
    return consentsOf(this.st, id => this.answeredPrompts.has(id));
  }

  /** No last reply in the mirror: previews come from read-ahead. */
  lastReply(): string | undefined { return undefined; }

  async transcript(s: AgentSession): Promise<TranscriptItem[]> {
    const text = await fetchSessionTranscript(this.host, s, true);
    if (!text) return [];
    return this.parsed.items(s.id, text, s.tool);
  }

  private exec(s: AgentSession) {
    return (command: string, timeout: number) => this.host.guestExec(s.profileID, command, timeout);
  }

  private target(s: AgentSession): PaneTarget | null {
    const w = tabIndex(s);
    if (w == null) return null;
    const machine = buildListModel(this.st).machineIDs.has(s.profileID);
    const display = (s.launchDisplay as string | undefined) ?? undefined;
    const alt = machine && s.windowID && display && s.title && s.title !== display ? s.title : undefined;
    return paneTargetChat({ window: w, windowID: s.windowID, display, alsoDisplay: alt });
  }

  /** The last lines on its screen (null: no live tab, or unreadable). */
  async screen(s: AgentSession, lines = 40): Promise<string | null> {
    const w = tabIndex(s);
    if (w == null || hasEnded(s)) return null;
    try {
      const out = await this.exec(s)(
        `tmux capture-pane -p -J -t bromure:${w} 2>/dev/null `
        + "| awk 'NF{n=NR} {l[NR]=$0} END{for(i=1;i<=n;i++)print l[i]}' | tail -n " + lines, 10);
      return out.replace(/^\n+|\n+$/g, '');
    } catch { return null; }
  }

  async send(s: AgentSession, text: string): Promise<void> {
    const r = await followSessionSend(text, async (action, body, within) => {
      try {
        const json = await this.host.request<any>('POST', `/agent-sessions/${seg(s.id)}/${action}`, body,
          { timeoutMs: Math.max(1, Math.min(12, Math.ceil(within))) * 1000, allowError: true });
        return { status: typeof json?.status === 'number' ? json.status : 200, json: json ?? {} };
      } catch (e: any) {
        if (typeof e?.status === 'number') return { status: e.status, json: { error: e.message } };
        return null;
      }
    });
    if (r.t !== 'delivered') throw new InboxError(r.why);
  }

  async pressKeys(s: AgentSession, keys: string[]): Promise<void> {
    const t = this.target(s);
    if (tabIndex(s) == null || hasEnded(s) || !t) throw new InboxError('That session has no live tab to type into.');
    if (!keys.length || keys.length > 12 || !keys.every(k => ALLOWED_KEYS.has(k))) {
      throw new InboxError('Keys must be 1–12 of: ' + [...ALLOWED_KEYS].sort().join(' '));
    }
    const cmd = prelude(t) + 'if _bg; then '
      + keys.map(k => 'tmux send-keys -t "$_bt" ' + k).join(' && sleep 0.15 && ') + '; fi';
    let out: string;
    try { out = await this.exec(s)(cmd, 15); }
    catch (e: any) { throw new InboxError(e?.message ?? GONE); }
    if (refusalIn(out)) throw new InboxError('That session\'s tab no longer shows its agent — nothing was pressed.');
  }

  async answerQuestions(s: AgentSession, keys: string[]): Promise<void> {
    const w = tabIndex(s);
    if (w == null || hasEnded(s)) throw new InboxError('That session has no live tab to answer in.');
    if (!keys.length || keys.length > 64 || !keys.every(k => ALLOWED_KEYS.has(k) || confirmPayload(k) != null || textPayload(k) != null)) throw new InboxError('Not an answer.');
    let shown = '';
    try {
      shown = await this.exec(s)(`tmux capture-pane -p -t bromure:${w} 2>/dev/null | grep -qiE '${PICKER_FOOTER}' && echo BROMURE_PICKER`, 8);
    } catch {}
    if (!shown.includes('BROMURE_PICKER')) throw new InboxError("The question isn't on the agent's screen anymore.");
    let out = '';
    try { out = await this.exec(s)(answerKeysCommand(this.target(s) ?? paneTargetChat({ window: w }), keys), 60); }
    catch (e: any) { out = String(e?.message ?? ''); if (!refusalIn(out)) throw new InboxError(out || GONE); }
    if (refusalIn(out)) throw new InboxError('That session\'s tab no longer shows its agent — nothing was answered.');
  }

  markRead(id: string) {
    const s = this.sessions().find(x => x.id === id);
    if (!s || typeof s.replies !== 'number') return;
    if (s.replies > ((s.readReplies as number) ?? 0)) this.host.send('POST', `/agent-sessions/${seg(id)}/read`, { seen: s.replies });
  }

  async answerTask(taskID: string, askID: string | undefined, text: string): Promise<boolean> {
    const body: Record<string, unknown> = { text };
    if (askID) body.ask = askID;
    try {
      const r = await this.host.request<any>('POST', `/tasks/${seg(taskID)}/answer`, body, { timeoutMs: 180_000, allowError: true });
      return r?.ok === true;
    } catch { return false; }
  }

  answerConsent(id: string, choice: number): boolean {
    const p = (this.st?.pendingPrompts ?? []).find((x: any) => x?.id === id);
    if (!p || this.answeredPrompts.has(id)) return false;
    this.answeredPrompts.add(id);
    // Through the window's prompt cards, so the card goes down with it.
    // Not sent, or it didn't arrive: back in the list, to answer again
    // (kept out, the host would time out to its fallback with no way to
    // answer here -- Finding CWE-252, "Failed consent POST permanently
    // hides a pending prompt on the mirror").
    void promptInbox(this.host).answer(id, choice, false).then(ok => {
      if (!ok) { this.answeredPrompts.delete(id); this.host.refreshSoon(); }
    });
    return true;
  }

  openChat(id: string) { this.ui.openChat(id); }
  openTask(id: string) { this.ui.openTask(id); }
}

export type SendResult = { t: 'delivered'; how: string } | { t: 'failed'; why: string } | { t: 'unknown'; why: string };

/** RemoteHostController.followSessionSend: `send`, then `send-status`
 *  every 2 s until it says how it ended, within 120 s. */
export async function followSessionSend(
  text: string,
  request: (action: string, body: Record<string, unknown>, within: number) => Promise<{ status: number; json: any } | null>,
  wait: (s: number) => Promise<void> = s => new Promise(r => setTimeout(r, s * 1000)),
  now: () => number = () => performance.now() / 1000,
  deadline = 120, interval = 2, sendBudget = 30,
): Promise<SendResult> {
  const first = await request('send', { text }, sendBudget);
  if (!first) return { t: 'unknown', why: "Couldn't reach the host: the message may not have been sent." };
  const ended = sendOutcome(first, false);
  if (ended) return ended;
  const op = first.json?.op;
  if (typeof op !== 'string') return { t: 'unknown', why: "The host didn't say whether the message went in." };
  const end = now() + deadline;
  for (;;) {
    const left = end - now();
    if (left <= interval) break;
    await wait(interval);
    const r = await request('send-status', { op }, end - now());
    if (!r) continue;
    const e = sendOutcome(r, true);
    if (e) return e;
  }
  return { t: 'unknown', why: 'The message is still being delivered: check the session before sending it again.' };
}

export function sendOutcome(r: { status: number; json: any }, statusCheck: boolean): SendResult | null {
  const why = r.json?.error;
  if (typeof why === 'string') {
    if (statusCheck && why === 'unknown send') return { t: 'unknown', why: 'The host lost track of the message: check the session before sending it again.' };
    return { t: 'failed', why };
  }
  const d = r.json?.delivery;
  if (d === 'pending') return null;
  if (typeof d === 'string' && ['typed', 'queued', 'resumed'].includes(d)) return { t: 'delivered', how: d };
  if (d == null && r.status === 200 && r.json?.ok === true) return { t: 'delivered', how: 'sent' };
  return r.status === 200 || r.status === 202
    ? { t: 'unknown', why: "The host didn't say whether the message went in." }
    : { t: 'failed', why: `The host answered ${r.status}.` };
}
