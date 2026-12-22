import { describe, expect, it } from 'vitest';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { composing, keyOwnedByControl } from '../src/ui/keys';

/** A minimal element: `closest` walks up `parent`, matching on `tag` (or
 *  `role`) the way the real selector list would. */
class El {
  constructor(public tag: string, public parent: El | null = null, public role?: string, public type?: string) {}
  get tagName() { return this.tag.toUpperCase(); }
  closest(_sel: string): El | null {
    for (let e: El | null = this; e; e = e.parent) {
      if (['button', 'input', 'textarea', 'select', 'a'].includes(e.tag) || e.role === 'button') return e;
    }
    return null;
  }
  contains(o: unknown): boolean {
    for (let e = o as El | null; e; e = e.parent) if (e === this) return true;
    return false;
  }
}

describe('Enter on a focused control belongs to that control (CWE-451)', () => {
  const reader = new El('div');
  const decline = new El('button', reader);
  const label = new El('span', decline);

  it('Enter, Space or Tab on a focused Decline is the button\'s, not the reader\'s shortcut', () => {
    expect(keyOwnedByControl({ key: 'Enter', target: decline }, reader)).toBe(true);
    expect(keyOwnedByControl({ key: ' ', target: decline }, reader)).toBe(true);
    expect(keyOwnedByControl({ key: 'Tab', target: decline }, reader)).toBe(true);
    expect(keyOwnedByControl({ key: 'Enter', target: label }, reader)).toBe(true);
  });

  it('on the reader itself, Enter is still the primary action', () => {
    expect(keyOwnedByControl({ key: 'Enter', target: reader }, reader)).toBe(false);
    expect(keyOwnedByControl({ key: 'Enter', target: new El('div', reader) }, reader)).toBe(false);
  });

  it('other shortcuts keep working with a button focused', () => {
    for (const key of ['j', 'k', 'e', '1', 'ArrowDown', 'Escape']) {
      expect(keyOwnedByControl({ key, target: decline }, reader)).toBe(false);
    }
  });

  it('Return in a one-line text field still means the default; Space and Tab stay the field\'s', () => {
    const form = new El('div');
    const address = new El('input', form, undefined, 'text');
    const check = new El('input', form, undefined, 'checkbox');
    const notes = new El('textarea', form);
    expect(keyOwnedByControl({ key: 'Enter', target: address }, form)).toBe(false);
    expect(keyOwnedByControl({ key: ' ', target: address }, form)).toBe(true);
    expect(keyOwnedByControl({ key: 'Tab', target: address }, form)).toBe(true);
    expect(keyOwnedByControl({ key: 'Enter', target: check }, form)).toBe(true);
    expect(keyOwnedByControl({ key: 'Enter', target: notes }, form)).toBe(true);
  });

  it('a sheet\'s window listener only yields to the sheet\'s own buttons', () => {
    const sheet = new El('div');
    const cancel = new El('button', sheet);
    const behind = new El('button', new El('div'));
    expect(keyOwnedByControl({ key: 'Enter', target: cancel }, sheet)).toBe(true);
    expect(keyOwnedByControl({ key: 'Enter', target: behind }, sheet)).toBe(false);
    expect(keyOwnedByControl({ key: 'Enter', target: null }, sheet)).toBe(false);
  });

  it('every container Return shortcut that acts on a choice checks it first', () => {
    const src = (p: string) => readFileSync(new URL('../src/' + p, import.meta.url), 'utf8');
    expect(src('features/inbox/InboxView.tsx').match(/keyOwnedByControl\(e, e\.currentTarget\)/g)?.length).toBe(2);
    expect(src('features/connect/TrustPrompts.tsx')).toMatch(/key === 'Enter' && !keyOwnedByControl\(e, e\.currentTarget\)\) \{ e\.preventDefault\(\); onTrust\(\)/);
    expect(src('features/security/prompts/PromptsOverlay.tsx')).toMatch(/keyOwnedByControl\(e, box\.current\)\) return;/);
    expect(src('features/machines/parts.tsx')).toMatch(/keyOwnedByControl\(e, box\.current\)\) return;/);
    expect(src('features/machines/RewindSheet.tsx')).toMatch(/keyOwnedByControl\(e, box\.current\)\) return;/);
    expect(src('features/boards/kanban.tsx')).toMatch(/key === 'Enter' && !keyOwnedByControl\(e, box\.current\)/);
    expect(src('features/connect/ConnectScreen.tsx')).toMatch(/closest\('\.cx-step-inline'\) && !keyOwnedByControl\(e, e\.currentTarget\)/);
    expect(src('features/security/lineage/NetworkLineage.tsx')).toMatch(/!keyOwnedByControl\(e, box\.current\)\) \{ e\.preventDefault\(\); onClose\(\)/);
  });
});

// Finding: "Confirming IME text with Enter can start an SSH connection":
// Return in a one-line field went to the sheet's default even when it only
// confirmed an input method's candidate.
describe("an input method's Enter is the field's", () => {
  const form = new El('div');
  const name = new El('input', form, undefined, 'text');

  it('the finding: Enter confirming a candidate in Name is the field\'s; the next plain Enter connects', () => {
    expect(keyOwnedByControl({ key: 'Enter', target: name, isComposing: true }, form)).toBe(true);
    expect(keyOwnedByControl({ key: 'Enter', target: name, nativeEvent: { isComposing: true } }, form)).toBe(true);
    // Safari: the confirming Enter comes with keyCode 229.
    expect(keyOwnedByControl({ key: 'Enter', target: name, keyCode: 229 }, form)).toBe(true);
    expect(keyOwnedByControl({ key: 'Enter', target: name, nativeEvent: { isComposing: false, keyCode: 13 } }, form)).toBe(false);
  });

  it('composing: either the event or its native event says so', () => {
    expect(composing({})).toBe(false);
    expect(composing({ isComposing: false, keyCode: 13 })).toBe(false);
    expect(composing({ isComposing: true })).toBe(true);
    expect(composing({ nativeEvent: { keyCode: 229 } })).toBe(true);
  });

  it('every Return that acts checks for an input method (or leaves the key to the control first)', () => {
    const root = new URL('../src/', import.meta.url).pathname;
    const files: string[] = [];
    const walk = (d: string) => { for (const n of readdirSync(d)) { const p = d + '/' + n; if (statSync(p).isDirectory()) walk(p); else if (/\.tsx?$/.test(n)) files.push(p); } };
    walk(root.replace(/\/$/, ''));
    // After a keyOwnedByControl return (the helper checks), or not in a field.
    const exempt = [/security\/SecurityWindow\.tsx$/, /terminal\/GridStage\.tsx$/, /prompts\/PromptsOverlay\.tsx$/,
      /machines\/parts\.tsx$/, /machines\/RewindSheet\.tsx$/, /ui\/keys\.ts$/];
    const bare: string[] = [];
    for (const f of files) {
      if (exempt.some(r => r.test(f))) continue;
      readFileSync(f, 'utf8').split('\n').forEach((l, i) => {
        if (/key === 'Enter'/.test(l) && !/[cC]omposing\(e\)|keyOwnedByControl/.test(l)) bare.push(`${f.slice(root.length)}:${i + 1}`);
      });
    }
    expect(bare).toEqual([]);
    // The Electron browser's address bar (an inline script, outside src).
    expect(readFileSync(new URL('../electron/browser.ts', import.meta.url), 'utf8'))
      .toMatch(/e\.key === 'Enter' && !e\.isComposing && e\.keyCode !== 229/);
  });
});
