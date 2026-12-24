// Console presence (ConsolePresence.swift): how long ago this client's user
// was active, sent as X-Bromure-Console-Idle-Ms on every GET /state. The
// server reads it two ways: a stamped /state is a rich client that is
// connected and can show its questions (PendingPromptBroker.hasLiveListener,
// within 10 s: without it a workspace's start question, a network consent or
// the compromised-workspace wipe is answered "later" at once, unseen), and
// the idle time routes agent browser streams to the console used last and
// keeps the terminals in use up (Memory saver).

export const CONSOLE_IDLE_HEADER = 'X-Bromure-Console-Idle-Ms';

let lastActive = -Infinity;
let watching = false;

/** The user did something in this window. */
export function noteActive(now = Date.now()) { lastActive = now; }

function watch() {
  if (watching || typeof window === 'undefined') return;
  watching = true;
  const on = () => noteActive();
  for (const ev of ['pointerdown', 'keydown', 'wheel', 'focus'] as const) window.addEventListener(ev, on, { capture: true, passive: true });
  if (typeof document !== 'undefined' && document.hasFocus?.()) noteActive();
}

/** 0 while the window has the focus; else the time since the user's last
 *  action here (a large number: never). */
export function consoleIdleMs(now = Date.now(), focused = typeof document !== 'undefined' && !!document.hasFocus?.()): number {
  watch();
  if (focused) { lastActive = now; return 0; }
  return lastActive === -Infinity ? Math.floor(Number.MAX_SAFE_INTEGER / 4) : Math.max(0, Math.round(now - lastActive));
}

export const presenceHeaders = (): Record<string, string> => ({ [CONSOLE_IDLE_HEADER]: String(consoleIdleMs()) });
