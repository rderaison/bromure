// SF Mono advances 0.618 em; a page can't reach it (Chromium hides the
// system's private faces), so the platform monospace is tracked to that
// advance: `--chat-mono-track` on the chat's root, for code and labels.
let track: string | undefined;

function measure(el: HTMLElement): string | undefined {
  if (track !== undefined) return track;
  const probe = document.createElement('span');
  probe.style.cssText = 'position:absolute;visibility:hidden;white-space:pre;font:100px var(--font-mono)';
  probe.textContent = '0'.repeat(10);
  el.appendChild(probe);
  const advance = probe.getBoundingClientRect().width / 1000;
  probe.remove();
  // No layout yet or no face: leave it uncached to try again.
  if (!(advance > 0.4 && advance < 0.8)) return undefined;
  return (track = `${(0.618 - advance).toFixed(4)}em`);
}

/** A ref callback for the chat's root. */
export function applyMonoTrack(el: HTMLElement | null) {
  if (!el) return;
  const set = () => { const t = measure(el); if (t) el.style.setProperty('--chat-mono-track', t); };
  set();
  // A face still loading measures as its fallback: measure again once fonts settle.
  if (track === undefined) void document.fonts?.ready.then(set);
}
