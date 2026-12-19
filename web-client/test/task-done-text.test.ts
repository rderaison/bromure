import { describe, it, expect } from 'vitest';
import { doneText } from '../src/features/boards/model';

// The Done card's outcome line says what became of a merged task's branch
// and checkout (TaskLandingText.checkoutSuffix).
describe('Done card outcome', () => {
  it('says whether the branch and checkout were removed or kept', () => {
    const t: any = { stage: 'done', completion: { merged: { target: 'main', verified: true } }, checkoutRemoved: true };
    expect(doneText(t)).toBe('Merged into main · branch and checkout removed');
    expect(doneText({ ...t, checkoutRemoved: false })).toBe('Merged into main · branch and checkout kept');
    expect(doneText({ ...t, checkoutRemoved: undefined })).toBe('Merged into main');
  });
});
