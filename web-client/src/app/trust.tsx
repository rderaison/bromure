// Host-key TOFU, changed-key warning and password fallback prompts, shown as
// sheets by the connect UI. The RemoteHost awaits these promises.
//
// Every prompt waits its turn in a queue, each answered once. There was one
// global prompt: a second connection's (a mirror reconnecting while another
// host was being opened) replaced the first's without answering it, and that
// connection waited forever, open, with nothing on screen to finish or
// cancel it (Finding CWE-362, "Concurrent trust prompts strand an SSH
// connection"). A connection that stops answers its own prompts with no
// (`cancel`).

import type { HostKeyInfo, HostTarget } from '../core/remote/host';

/** Whose prompt it is: the connection that asked (see `cancel`). */
export type PromptOwner = object;

export type Prompt = (
  | { kind: 'confirm'; info: HostKeyInfo; host: HostTarget; resolve: (ok: boolean) => void }
  | { kind: 'changed'; info: HostKeyInfo; host: HostTarget; resolve: (ok: boolean) => void }
  | { kind: 'password'; host: HostTarget; attempt: number; resolve: (pw: string | null) => void }
) & { owner?: PromptOwner };

/** The prompts waiting, oldest first. A new array on every change, so it's
 *  a stable snapshot for useSyncExternalStore. */
let queue: readonly Prompt[] = [];
const listeners = new Set<() => void>();
const emit = () => { for (const l of [...listeners]) l(); };
const add = (p: Prompt) => { queue = [...queue, p]; emit(); };
/** Take `p` out; false when it was answered already. */
const take = (p: Prompt) => {
  if (!queue.includes(p)) return false;
  queue = queue.filter(x => x !== p);
  emit();
  return true;
};

// Dev/test only: `?autotrust=1` together with a dev relay skips the TOFU sheet
// (scripted screenshots against the local demo server).
const autoTrust = (import.meta.env?.DEV || new URLSearchParams(location.search).has('devRelay'))
  && new URLSearchParams(location.search).get('autotrust') === '1';

const shotTest = window.bromureElectron?.shotTest;
let shotPasswordUsed = false;

export const hostTrust = {
  /** The oldest prompt waiting, if any. */
  current: (): Prompt | null => queue[0] ?? null,
  /** Every prompt waiting, oldest first. */
  pending: (): readonly Prompt[] => queue,
  subscribe(l: () => void) { listeners.add(l); return () => listeners.delete(l); },
  confirm(info: HostKeyInfo, host: HostTarget, owner?: PromptOwner) {
    if (autoTrust || shotTest) return Promise.resolve(true);
    return new Promise<boolean>(resolve => {
      const p: Prompt = { kind: 'confirm', info, host, owner, resolve: ok => { if (take(p)) resolve(ok); } };
      add(p);
    });
  },
  changed(info: HostKeyInfo, host: HostTarget, owner?: PromptOwner) {
    return new Promise<boolean>(resolve => {
      const p: Prompt = { kind: 'changed', info, host, owner, resolve: ok => { if (take(p)) resolve(ok); } };
      add(p);
    });
  },
  password(host: HostTarget, attempt: number, owner?: PromptOwner) {
    if (shotTest?.password && !shotPasswordUsed) { shotPasswordUsed = true; return Promise.resolve(shotTest.password); }
    return new Promise<string | null>(resolve => {
      const p: Prompt = { kind: 'password', host, attempt, owner, resolve: pw => { if (take(p)) resolve(pw); } };
      add(p);
    });
  },
  /** The connection `owner` stopped (closed, or replaced by a new one for
   *  its host): its prompts are answered no — a host key untrusted, no
   *  password — so its connect fails instead of waiting. */
  cancel(owner: PromptOwner) {
    for (const p of queue.filter(x => x.owner === owner)) {
      if (p.kind === 'password') p.resolve(null); else p.resolve(false);
    }
  },
};
