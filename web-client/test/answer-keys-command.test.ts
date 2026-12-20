import { describe, expect, it } from 'vitest';
import { answerKeysCommand, paneTargetChat, prelude, PICKER_VISIBLE_IN_TARGET } from '../src/features/stage/transcript/guestCommands';

// Finding: "Inbox reports a submitted answer when the final Enter fails".
// A round's digit went in, its Enter didn't; the trailing digit check's 0
// hid that, and the session was marked read. Every key tmux refuses fails
// the answer (PaneTypeGuard.answerKeysCommand, CodingTasksTests).
describe('answerKeysCommand', () => {
  it('a key tmux refuses ends the answer with 1; digits only while the picker shows', () => {
    const t = paneTargetChat({ window: 3 });
    expect(answerKeysCommand(t, ['1', 'Right', 'Enter'])).toBe(prelude(t) + '_dg=; '
      + '{ _bg || exit 1; if ' + PICKER_VISIBLE_IN_TARGET + '; then tmux send-keys -t "$_bt" -l 1 || exit 1; _dg=1; fi; }; sleep 1; '
      + '{ _bg || exit 1; tmux send-keys -t "$_bt" Right || exit 1; }; sleep 1; '
      + '{ _bg || exit 1; tmux send-keys -t "$_bt" Enter || exit 1; }; [ -n "$_dg" ]');
    expect(answerKeysCommand(t, ['; rm -rf /'])).toBe('');
  });
});
