import { afterEach, describe, expect, it, vi } from 'vitest';

// One helper tracks the platform monospace to SF Mono's 0.618 em advance for
// the inbox, editor, chat and boards. A reading taken before layout must not
// stick; a real one is kept.
function fakeDom(widths: number[]) {
  const probe = { style: { cssText: '' }, textContent: '', remove() {}, getBoundingClientRect: () => ({ width: widths.shift() ?? 0 }) };
  (globalThis as any).document = { createElement: () => probe };
  const vars: Record<string, string> = {};
  const el = { appendChild() {}, style: { setProperty: (k: string, v: string) => { vars[k] = v; } } };
  return { el: el as unknown as HTMLElement, vars };
}

afterEach(() => { delete (globalThis as any).document; vi.resetModules(); });

describe('mono tracking', () => {
  it('tracks Menlo (0.602 em) out to SF Mono, and keeps the reading', async () => {
    const { measureMonoTrack } = await import('../src/ui/monoTrack');
    const { el } = fakeDom([602, 999]);
    expect(measureMonoTrack(el)).toBe('0.0160em');
    expect(measureMonoTrack(el)).toBe('0.0160em');
  });
  it('does not keep a reading taken before layout', async () => {
    const { measureMonoTrack, applyMonoTrack } = await import('../src/ui/monoTrack');
    const { el, vars } = fakeDom([0, 600]);
    applyMonoTrack(el, '--x-mono-track');
    expect(vars['--x-mono-track']).toBeUndefined();
    expect(measureMonoTrack(el)).toBe('0.0180em');
  });
});
