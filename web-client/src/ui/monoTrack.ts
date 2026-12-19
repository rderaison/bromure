// SF Mono advances 0.618 em, and a page can't load it: Chromium hides the
// system's private faces, and it can't be shipped. So the platform's
// monospace is tracked to the same advance and code keeps the Mac's columns.
// Each surface sets the result as its own CSS variable on its root.

import { useLayoutEffect, type RefObject } from 'react';

let track: string | undefined;

/** The letter-spacing, in em, that brings the platform monospace to SF
 *  Mono's advance. Undefined while nothing has laid out (a hidden root, or
 *  no face yet); only a real reading is kept. */
export function measureMonoTrack(el: HTMLElement): string | undefined {
  if (track !== undefined) return track;
  const probe = document.createElement('span');
  probe.style.cssText = 'position:absolute;visibility:hidden;white-space:pre;font:100px var(--font-mono)';
  probe.textContent = '0'.repeat(10);
  el.appendChild(probe);
  const advance = probe.getBoundingClientRect().width / 1000;
  probe.remove();
  if (!(advance > 0.4 && advance < 0.8)) return undefined;
  return (track = `${(0.618 - advance).toFixed(4)}em`);
}

/** Sets `cssVar` on `el`, and again once fonts settle if the first reading
 *  came too early (a face still loading measures as its fallback). */
export function applyMonoTrack(el: HTMLElement | null, cssVar: string) {
  if (!el) return;
  const set = () => { const t = measureMonoTrack(el); if (t) el.style.setProperty(cssVar, t); };
  set();
  if (track === undefined) void document.fonts?.ready.then(set);
}

export function useMonoTrack(ref: RefObject<HTMLElement | null>, cssVar: string) {
  useLayoutEffect(() => applyMonoTrack(ref.current, cssVar), [ref, cssVar]);
}
