// The shared protocol fixtures (Tests/Fixtures/protocol): Claude's and Codex's
// input box is found where a message may be typed, and never in a dialog.
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { composerRow } from '../src/features/inbox/screen';
import { TAIL_ROWS } from '../src/features/stage/transcript/guestCommands';

const cases: { name: string; agent: string | null; open: boolean; screen: string }[] =
  JSON.parse(readFileSync(new URL('../../Tests/Fixtures/protocol/menu.json', import.meta.url), 'utf8'));

describe('shared menu fixtures', () => {
  for (const c of cases.filter(c => c.agent === 'claude' || c.agent === 'codex')) {
    it.skipIf(process.platform === 'win32')(c.name, () => {
      const tail = execFileSync('/bin/sh', ['-c', TAIL_ROWS], { input: c.screen + '\n', encoding: 'utf8' });
      const lines = tail.split('\n').slice(0, -1);
      expect(lines.length).toBeLessThanOrEqual(30);
      const box = composerRow(lines, c.agent);
      if (c.open) expect(box).toBe(-1);
      // Not every screen draws the box (a blank one, a bare prompt).
      else if (c.agent === 'codex' || c.screen.includes('───')) expect(box).toBeGreaterThanOrEqual(0);
    });
  }
});
