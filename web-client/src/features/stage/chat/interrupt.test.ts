import { describe, expect, it } from 'vitest';
import { interruptKey, screenShowsBusy } from './interrupt';

describe('interrupt key', () => {
  it('reads the busy line, else the agent kind', () => {
    expect(interruptKey('… (esc to interrupt)\n\n\n', 'grok')).toBe('Escape');
    expect(interruptKey('Working (ctrl+c to interrupt)', 'claude')).toBe('C-c');
    expect(interruptKey('thinking [stop]', 'codex')).toBe('C-c');
    expect(interruptKey('', 'grok')).toBe('C-c');
    expect(interruptKey('', 'claude')).toBe('Escape');
  });
  it('only the last 14 lines with text count', () => {
    const old = 'esc to interrupt\n' + Array.from({ length: 14 }, (_, i) => 'line ' + i).join('\n');
    expect(screenShowsBusy(old)).toBe(false);
    expect(screenShowsBusy('x\nesc to interrupt\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n')).toBe(true);
  });
});
