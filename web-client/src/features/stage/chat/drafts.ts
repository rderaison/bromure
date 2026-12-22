// What's typed in a session's composer, kept outside it: the chat remounts
// when the session goes to sleep or ends, when you switch session or open
// the terminal, and a send that failed gives its draft back after that too.

import { useCallback, useSyncExternalStore } from 'react';

export interface Draft { text: string; files: File[]; notice: string | null }
const EMPTY: Draft = { text: '', files: [], notice: null };

const drafts = new Map<string, Draft>();
const listeners = new Set<() => void>();

type Change<T> = T | ((v: T) => T);
const applied = <T,>(c: Change<T>, v: T): T => typeof c === 'function' ? (c as (v: T) => T)(v) : c;

export const getDraft = (key: string) => drafts.get(key) ?? EMPTY;
export function setDraft<K extends keyof Draft>(key: string, field: K, c: Change<Draft[K]>) {
  const d = { ...getDraft(key) };
  d[field] = applied(c, d[field]);
  if (!d.text && !d.files.length && !d.notice) drafts.delete(key); else drafts.set(key, d);
  for (const l of [...listeners]) l();
}

const subscribe = (l: () => void) => { listeners.add(l); return () => { listeners.delete(l); }; };
export function useDraft(key: string) {
  const d = useSyncExternalStore(subscribe, () => getDraft(key));
  return {
    ...d,
    setText: useCallback((c: Change<string>) => setDraft(key, 'text', c), [key]),
    setFiles: useCallback((c: Change<File[]>) => setDraft(key, 'files', c), [key]),
    setNotice: useCallback((c: Change<string | null>) => setDraft(key, 'notice', c), [key]),
  };
}
