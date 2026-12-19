// SF Mono can't be loaded by a page: the stand-in monospace face is tracked
// to SF Mono's 0.618 em advance so a path runs as long as on the Mac (as the
// inbox does). Set as --bx-mono-track on a root; `.bx-mono` uses it.

import { useLayoutEffect, type RefObject } from 'react';

let track: string | undefined;

function measure(el: HTMLElement): string | undefined {
  if (track !== undefined) return track;
  const probe = document.createElement('span');
  probe.style.cssText = 'position:absolute;visibility:hidden;white-space:pre;font:100px var(--font-mono)';
  probe.textContent = '0'.repeat(10);
  el.appendChild(probe);
  const advance = probe.getBoundingClientRect().width / 1000;
  probe.remove();
  // No layout yet, or no face: leave it uncached to try again.
  if (!(advance > 0.4 && advance < 0.8)) return undefined;
  return (track = `${(0.618 - advance).toFixed(4)}em`);
}

export function useMonoTrack(ref: RefObject<HTMLElement | null>) {
  useLayoutEffect(() => {
    const set = () => { const el = ref.current; const t = el && measure(el); if (el && t) el.style.setProperty('--bx-mono-track', t); };
    set();
    if (track === undefined) void document.fonts?.ready.then(set);
  }, [ref]);
}
