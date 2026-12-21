import { describe, expect, it } from 'vitest';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  answerKeysCommand, confirmKey, paneTargetChat, paneTargetIndex, prelude, PICKER_VISIBLE_IN_TARGET,
} from '../src/features/stage/transcript/guestCommands';

// Finding: "Inbox reports a submitted answer when the final Enter fails".
// A round's digit went in, its Enter didn't; the trailing digit check's 0
// hid that, and the session was marked read. Every key tmux refuses fails
// the answer (PaneTypeGuard.answerKeysCommand, CodingTasksTests).
describe('answerKeysCommand', () => {
  it('a key tmux refuses ends the answer with 1; digits only while the picker shows', () => {
    const t = paneTargetChat({ window: 3 });
    expect(answerKeysCommand(t, ['1', 'Right', 'Enter'])).toBe(prelude(t) + '_dg=; '
      + '{ _bg || exit 1; if ' + PICKER_VISIBLE_IN_TARGET + '; then tmux send-keys -t "$_bt" -l 1 || exit 1; _dg=1; _dk=\'1\'; '
      + 'elif [ -z "$_dg" ]; then exit 1; fi; }; sleep 1; '
      + '{ _bg || exit 1; tmux send-keys -t "$_bt" Right || exit 1; }; sleep 1; '
      + '{ _bg || exit 1; tmux send-keys -t "$_bt" Enter || exit 1; }; [ -n "$_dg" ]');
    expect(answerKeysCommand(t, ['; rm -rf /'])).toBe('');
  });

  // Finding: "A late picker can submit the default option after the selected
  // digit was skipped". The digit found no picker; one that showed up during
  // the beat had its default row highlighted, and the confirm's Enter
  // answered it. The confirm needs the digit in (GuardedTypeTests.latePicker).
  it('a confirm goes in only after its digit did', () => {
    const t = paneTargetChat({ window: 3 });
    const cmd = answerKeysCommand(t, ['2', confirmKey('Beta option')!]);
    const [digit, confirm] = cmd.slice((prelude(t) + '_dg=; ').length).split('; sleep 1; ');
    expect(digit).toContain('elif [ -z "$_dg" ]; then exit 1; fi; }');
    expect(confirm.startsWith('{ _bg || exit 1; [ -n "$_dg" ] || exit 1; ')).toBe(true);
  });
});

// Finding: "Wrapped option labels make a pending picker answer look
// delivered". Against a real tmux (skipped without one), as GuardedTypeTests
// does: an older picker that wraps the picked label across rows still gets
// its Enter; one still up that doesn't show the option gets no blind Enter
// and the answer fails.
const TMUX = ['/opt/homebrew/bin/tmux', '/usr/local/bin/tmux', '/usr/bin/tmux',
  path.join(os.homedir(), 'Library/Application Support/BromureSidecar/bin/tmux'),
  path.join(os.homedir(), 'Library/Application Support/BromureNative/bin/tmux')]
  .find((p) => fs.existsSync(p));

describe.skipIf(!TMUX)('answerKeysCommand confirm against tmux', () => {
  it('a wrapped label still gets its Enter; an unseen one fails the answer', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'akc-'));
    const env = { ...process.env, TMUX: '', TMUX_TMPDIR: dir,
      PATH: path.dirname(TMUX!) + ':/usr/bin:/bin', LC_ALL: 'en_US.UTF-8' };
    const sh = (c: string) => spawnSync('/bin/sh', ['-c', c], { env, encoding: 'utf8' });
    try {
      const footer = "\\nEnter to select · Esc to cancel\\n'";
      const first = "printf 'Which one?\\n\\n❯ 1. Alpha\\n  2. Beta option with a\\n     long label\\n" + footer;
      const scripts: Record<string, string> = {
        wrapped: first + "; IFS= read -rsn1 d; clear; "
          + "printf 'Which one?\\n\\n  1. Alpha\\n❯ 2. Beta option with a\\n     long label\\n" + footer + "; "
          + "IFS= read -rs x; clear; printf 'answered %s\\n' \"$d\"; exec -a claude cat",
        unseen: first + "; IFS= read -rsn1 d; clear; "
          + "printf 'Something else?\\n\\n❯ 1. Gamma\\n  2. Delta\\n" + footer + "; "
          + "IFS= read -rs x; echo GOT-ENTER; exec -a claude cat",
      };
      ['wrapped', 'unseen'].forEach((name, i) => {
        const file = path.join(dir, name + '.sh');
        fs.writeFileSync(file, scripts[name]);
        const make = i === 0 ? 'tmux new-session -d -s bromure -x 100 -y 20' : 'tmux new-window -t bromure:' + i;
        sh(make + ' "exec -a claude bash ' + file + '"');
      });
      sh('sleep 0.6');
      const keys = ['2', confirmKey('Beta option with a long label')!];
      expect(sh(answerKeysCommand(paneTargetIndex(0), keys)).status).toBe(0);
      expect(sh(answerKeysCommand(paneTargetIndex(1), keys)).status).not.toBe(0);
      sh('sleep 0.4');
      expect(sh('tmux capture-pane -p -t bromure:0').stdout).toContain('answered 2');
      expect(sh('tmux capture-pane -p -t bromure:1').stdout).not.toContain('GOT-ENTER');

      // Finding: "Whitespace removal can confirm the default on an unrelated
      // picker". The digit answered at once; a picker titled "Choose an
      // option" ("anoption" holds "no") came up within the beat. Only the
      // highlighted option counts: no Enter, and the answer fails.
      const replaced = path.join(dir, 'replaced.sh');
      fs.writeFileSync(replaced, "printf 'Proceed?\\n\\n❯ 1. yes\\n  2. no\\n" + footer + "; IFS= read -rsn1 d; clear; "
        + "printf 'Choose an option\\n\\n❯ 1. Alpha\\n  2. Beta\\n" + footer + "; IFS= read -rs x; echo GOT-ENTER; exec -a claude cat");
      sh('tmux new-window -t bromure:2 "exec -a claude bash ' + replaced + '"');
      sh('sleep 0.6');
      expect(sh(answerKeysCommand(paneTargetIndex(2), ['2', confirmKey('no')!])).status).not.toBe(0);
      sh('sleep 0.4');
      const screen = sh('tmux capture-pane -p -t bromure:2').stdout;
      expect(screen).toContain('Choose an option');
      expect(screen).not.toContain('GOT-ENTER');
    } finally {
      sh('tmux kill-server');
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }, 20000);

  // Finding: "Wrapped version numbers prevent picker confirmation in both
  // clients". A label wrapping before "3.12" is still that option's label;
  // a row indented like an option is the next option, not the label.
  it('a label wrapping before a version number is confirmed; the next option is not its label', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'akc-'));
    const env = { ...process.env, TMUX: '', TMUX_TMPDIR: dir,
      PATH: path.dirname(TMUX!) + ':/usr/bin:/bin', LC_ALL: 'en_US.UTF-8' };
    const sh = (c: string) => spawnSync('/bin/sh', ['-c', c], { env, encoding: 'utf8' });
    try {
      const footer = "\\nEnter to select · Esc to cancel\\n'";
      const picker = (rows: string) => "printf 'Which one?\\n\\n❯ 1. Alpha\\n" + rows + footer + "; IFS= read -rsn1 d; clear; "
        + "printf 'Which one?\\n\\n  1. Alpha\\n" + rows.replace('  2.', '❯ 2.') + footer + "; "
        + "IFS= read -rs x; clear; printf 'answered %s\\n' \"$d\"; exec -a claude cat";
      const scripts = [
        picker('  2. Use Python\\n     3.12 for tests\\n  3. No\\n'),
        picker('  2. Use Python\\n  3. 12 for tests\\n'),
      ];
      scripts.forEach((body, i) => {
        const file = path.join(dir, i + '.sh');
        fs.writeFileSync(file, body);
        const make = i === 0 ? 'tmux new-session -d -s bromure -x 100 -y 20' : 'tmux new-window -t bromure:' + i;
        sh(make + ' "exec -a claude bash ' + file + '"');
      });
      sh('sleep 0.6');
      const keys = ['2', confirmKey('Use Python 3.12 for tests')!];
      expect(sh(answerKeysCommand(paneTargetIndex(0), keys)).status).toBe(0);
      expect(sh(answerKeysCommand(paneTargetIndex(1), keys)).status).not.toBe(0);
      sh('sleep 0.4');
      expect(sh('tmux capture-pane -p -t bromure:0').stdout).toContain('answered 2');
      expect(sh('tmux capture-pane -p -t bromure:1').stdout).not.toContain('answered');
    } finally {
      sh('tmux kill-server');
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }, 20000);
});
