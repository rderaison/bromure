// Whether anyone can see the window. A hidden tab says so through the Page
// Visibility API; an Electron window hidden or minimised doesn't (its page
// stays "visible"), so the main process says it instead (win:seen).
//
// While nobody can: <html> carries `unseen` (every animation holds still),
// and what polls for the screen slows down, catching up at once on its return.
// While the window isn't focused it carries `unfocused`: the decorations rest
// (theme.css's motion budget), and nothing else changes pace.

let windowSeen = true;
const listeners = new Set<(seen: boolean) => void>();
let last: boolean | null = null;

function pageVisible(): boolean {
  return typeof document === 'undefined' || document.visibilityState !== 'hidden';
}

/** Whether the window can be seen now. */
export function isSeen(): boolean { return windowSeen && pageVisible(); }

function changed() {
  const now = isSeen();
  if (now === last) return;
  last = now;
  if (typeof document !== 'undefined') document.documentElement.classList.toggle('unseen', !now);
  for (const l of [...listeners]) l(now);
}

/** Called with the new answer each time it changes. */
export function onSeenChange(cb: (seen: boolean) => void): () => void {
  listeners.add(cb);
  return () => { listeners.delete(cb); };
}

/** For tests: what the Electron window last said. */
export function setWindowSeen(seen: boolean) { windowSeen = seen; changed(); }

/** A pause that ends early when the window comes back in sight: `ms` while
 *  it can be seen, `unseenMs` while it can't. */
export function seenDelay(ms: number, unseenMs: number): { done: Promise<void>; cancel: () => void } {
  let timer: ReturnType<typeof setTimeout> | null = null;
  let off: (() => void) | null = null;
  let resolve!: () => void;
  const done = new Promise<void>(r => { resolve = r; });
  const finish = () => { if (timer) clearTimeout(timer); timer = null; off?.(); off = null; resolve(); };
  if (isSeen()) timer = setTimeout(finish, ms);
  else {
    timer = setTimeout(finish, unseenMs);
    off = onSeenChange(seen => { if (seen) finish(); });
  }
  // A cancelled pause ends too, so whoever awaits it can see why and return.
  return { done, cancel: finish };
}

function focusChanged() {
  document.documentElement.classList.toggle('unfocused', !document.hasFocus());
}

if (typeof document !== 'undefined') {
  window.addEventListener('focus', focusChanged);
  window.addEventListener('blur', focusChanged);
  focusChanged();
  document.addEventListener('visibilitychange', changed);
  (globalThis as any).window?.bromureElectron?.onWindowSeen?.((seen: boolean) => setWindowSeen(seen));
  changed();
}
