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

interface ElementLike { closest?(sel: string): ElementLike | null; contains?(other: unknown): boolean; tagName?: string; type?: string }

/** Single-line fields: Enter does nothing there by itself (no <form>), so a
 *  sheet's Return still means its default (Connect from the add-server form). */
const LINE_FIELD = new Set(['text', 'search', 'url', 'email', 'tel', 'password', 'number', '']);

/** The key is the input method's: Enter (or Space) confirming a candidate
 *  while composing. It belongs to the field, never to a shortcut. Safari
 *  sends the confirming Enter with keyCode 229 and isComposing already off. */
export function composing(e: { isComposing?: boolean; keyCode?: number; nativeEvent?: { isComposing?: boolean; keyCode?: number } }): boolean {
  return !!(e.isComposing || e.nativeEvent?.isComposing || e.keyCode === 229 || e.nativeEvent?.keyCode === 229);
}

/** The focused control `key` belongs to, if it is one that handles the key
 *  itself (Enter, Space, Tab): a button, link, field or the like inside
 *  `container` (anywhere, when `container` is left out), never the container
 *  itself. Shortcuts should leave such a key alone. Enter in a single-line
 *  text field is not the field's: Return there still means the default --
 *  unless it confirms an input method's candidate (`composing`). */
export function keyOwnedByControl(e: { key: string; target: unknown } & Parameters<typeof composing>[0], container?: unknown): boolean {
  if (e.key !== 'Enter' && e.key !== ' ' && e.key !== 'Tab') return false;
  if (composing(e)) return true;
  const t = e.target as ElementLike | null;
  if (!t || typeof t.closest !== 'function' || t === container) return false;
  const hit = t.closest(CONTROL);
  if (!hit || hit === container) return false;
  if (e.key === 'Enter' && hit.tagName?.toUpperCase() === 'INPUT' && LINE_FIELD.has((hit.type ?? '').toLowerCase())) return false;
  const box = container as ElementLike | null | undefined;
  if (box && typeof box.contains === 'function' && !box.contains(hit)) return false;
  return true;
}
