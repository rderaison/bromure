import { describe, expect, it } from 'vitest';
import {
  deliveredExpired, shownQueued, offersEdit, offersDelete, queuedIcon, queuedStatus, withoutAttachments, isFileOnly,
  typedBecame, resolvedQueued, DELIVERED_SHOWN_MS, queuesNatively, type QueuedRow,
} from './queue';
import { DROP_DIR } from './model';

const delivered: QueuedRow = { id: 'd', text: 'hello there', handedOver: true, deliveredAt: 1000, baseline: 0 };

describe('queued strip', () => {
  it('a delivered row leaves after 30 s', () => {
    expect(deliveredExpired(delivered, 1000 + DELIVERED_SHOWN_MS - 1)).toBe(false);
    expect(deliveredExpired(delivered, 1000 + DELIVERED_SHOWN_MS)).toBe(true);
    expect(shownQueued([delivered, { id: 'h', text: 'x', held: true }], 1000 + DELIVERED_SHOWN_MS).map(q => q.id)).toEqual(['h']);
    // Taken back (held again): never expires.
    expect(deliveredExpired({ ...delivered, held: true }, 1e12)).toBe(false);
  });
  it('no Edit once the agent has it; Edit for failures and held rows', () => {
    expect(offersEdit(delivered)).toBe(false);
    expect(offersDelete(delivered)).toBe(false);
    expect(offersEdit({ id: 'f', text: 'x', held: true, failure: 'Not sent.' })).toBe(true);
    expect(offersEdit({ id: 'h', text: 'x', held: true })).toBe(true);
    expect(offersEdit({ id: 's', text: 'x', held: true, sending: true })).toBe(false);
  });
  it('icons and words', () => {
    expect(queuedIcon(delivered)).toBe('checkmark.circle');
    expect(queuedStatus(delivered, 'Claude Code').text).toBe('Delivered — queued by Claude Code');
    expect(queuedStatus(delivered, '').text).toBe('Delivered — queued by the agent');
    expect(queuedStatus({ id: 'q', text: 'x' }, 'Codex').text).toBe('Queued — Codex reads it next');
    expect(queuedIcon({ id: 'q', text: 'x' })).toBe('text.line.last.and.arrowtriangle.forward');
    expect(queuedIcon({ id: 'q', text: 'x', held: true, awaitingAnswer: true })).toBe('hand.raised');
    expect(queuesNatively('claude') && queuesNatively('omp') && queuesNatively('codex') && !queuesNatively('kimi')).toBe(true);
  });
});

describe('matching a queued message to its turn', () => {
  const img = `${DROP_DIR}/0_x_shot.png`;
  it('strips attachments', () => {
    expect(withoutAttachments(`look at this ${img} [Image #1]`)).toBe('look at this');
    expect(isFileOnly(img)).toBe(true);
    expect(isFileOnly(`hi ${img}`)).toBe(false);
  });
  it('words, words with files, files only', () => {
    const rows: QueuedRow[] = [
      { id: 'w', text: 'hello there', handedOver: true, baseline: 1 },
      { id: 'f', text: `look at this ${img}`, handedOver: true, baseline: 1 },
      { id: 'o', text: img, handedOver: true, baseline: 1 },
      { id: 'h', text: 'held one', held: true, baseline: 1 },
    ];
    expect([...resolvedQueued(rows, ['hello there'])]).toEqual([]);   // before its baseline
    const got = resolvedQueued(rows, ['old', 'hello there', '[Image #1] look at this', '[Image #1]', 'held one']);
    expect([...got].sort()).toEqual(['f', 'o', 'w']);
  });
  it('one turn resolves one row', () => {
    const rows: QueuedRow[] = [{ id: 'a', text: 'same', handedOver: true, baseline: 0 }, { id: 'b', text: 'same', handedOver: true, baseline: 0 }];
    expect([...resolvedQueued(rows, ['same'])]).toEqual(['a']);
  });
  // Finding CWE-362: a files-only message is on the strip with no text while
  // its files are staged; the previous turn, recorded late, used to take it
  // off, and the refusal that followed had no row to show on.
  it('a row still being sent is never resolved, so its failure has a row to show on', () => {
    const sending: QueuedRow = { id: 's', text: '', sending: true, baseline: 1 };
    const late = ['old', 'the previous message'];
    expect([...resolvedQueued([sending], late)]).toEqual([]);
    // Typed text contained in that late turn: the same.
    expect([...resolvedQueued([{ ...sending, text: 'previous' }], late)]).toEqual([]);
    // Refused: held with its failure, still unmatched.
    expect([...resolvedQueued([{ ...sending, text: img, sending: false, held: true, failure: 'x' }], [...late, '[Image #1]'])]).toEqual([]);
    // Typed: its own turn resolves it.
    expect([...resolvedQueued([{ ...sending, text: img, sending: false, handedOver: true }], [...late, '[Image #1]'])]).toEqual(['s']);
  });
  it('a typed message altered on the way in', () => {
    expect(typedBecame('please refactor the login flow now', 'please refactor the login flow too')).toBe(true);
    expect(typedBecame('short', 'short')).toBe(false);
  });
});
