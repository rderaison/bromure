/** Keyboard shortcuts that sit on a container (or on the window, for a sheet)
 *  must not take a key away from the control that has focus: Enter or Space
 *  on a focused button activates *that* button. Without this check, tabbing
 *  to Decline (or Cancel) and pressing Enter ran the default action instead,
 *  e.g. trusting a folder or a host key the user meant to refuse (CWE-451). */

const CONTROL = [
  'button', 'a[href]', 'input', 'textarea', 'select', 'summary',
  '[role="button"]', '[role="link"]', '[role="menuitem"]', '[role="checkbox"]',
  '[role="radio"]', '[role="switch"]', '[role="tab"]', '[role="option"]',
  '[contenteditable]:not([contenteditable="false"])',
].join(', ');

interface ElementLike { closest?(sel: string): ElementLike | null; contains?(other: unknown): boolean }

/** The focused control `key` belongs to, if it is one that handles the key
 *  itself (Enter, Space, Tab): a button, link, field or the like inside
 *  `container` (anywhere, when `container` is left out), never the container
 *  itself. Shortcuts should leave such a key alone. */
export function keyOwnedByControl(e: { key: string; target: unknown }, container?: unknown): boolean {
  if (e.key !== 'Enter' && e.key !== ' ' && e.key !== 'Tab') return false;
  const t = e.target as ElementLike | null;
  if (!t || typeof t.closest !== 'function' || t === container) return false;
  const hit = t.closest(CONTROL);
  if (!hit || hit === container) return false;
  const box = container as ElementLike | null | undefined;
  if (box && typeof box.contains === 'function' && !box.contains(hit)) return false;
  return true;
}
