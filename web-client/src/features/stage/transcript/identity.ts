// A transcript parsed again says the same about the rows it had already: those
// keep their objects, so what draws them (memoised by identity) is left alone,
// and only new or changed rows are drawn. What it says is still exactly what
// the whole parse says — this only chooses which object says it.
import type { TranscriptItem } from './types';

/** `next`, with each item equal to the one `prev` had under its id replaced
 *  by that one. `prev` itself when nothing at all changed. */
export function keepUnchanged(prev: readonly TranscriptItem[], next: TranscriptItem[]): TranscriptItem[] {
  if (!prev.length) return next;
  const byID = new Map<string, TranscriptItem>();
  for (const p of prev) byID.set(p.id, p);
  let same = prev.length === next.length;
  const out = next.map((n, i) => {
    const p = byID.get(n.id);
    const keep = p && p.timestamp === n.timestamp && equal(p.kind, n.kind) ? p : n;
    if (keep !== prev[i]) same = false;
    return keep;
  });
  return same ? (prev as TranscriptItem[]) : out;
}

/** Structural equality of plain parsed data (objects, arrays, primitives). */
export function equal(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null) {
    return typeof a === 'number' && typeof b === 'number' && Number.isNaN(a) && Number.isNaN(b);
  }
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) {
    const bb = b as unknown[];
    if (a.length !== bb.length) return false;
    for (let i = 0; i < a.length; i++) if (!equal(a[i], bb[i])) return false;
    return true;
  }
  const ak = Object.keys(a as object), bk = Object.keys(b as object);
  if (ak.length !== bk.length) return false;
  for (const k of ak) {
    if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
    if (!equal((a as Record<string, unknown>)[k], (b as Record<string, unknown>)[k])) return false;
  }
  return true;
}
