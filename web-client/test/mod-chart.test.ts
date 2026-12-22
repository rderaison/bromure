import {describe, expect, it} from 'vitest';
import {niceTicks, smoothPath} from '../src/features/stage/chat/ModChart';

describe('Mod charts', () => {
  it('puts grid lines at round values that cover the data', () => {
    expect(niceTicks(0,61)).toEqual([0,25,50,75]);
    expect(niceTicks(-21,12)).toEqual([-40,-20,0,20]);
    expect(niceTicks(0,0.3)).toEqual([0,0.1,0.2,0.3]);
    for (const [lo,hi] of [[0,1],[3,3],[0,0],[-5,-5],[1e9,3e9],[0.00012,0.0009]]) {
      const t = niceTicks(lo,hi);
      expect(t[0]).toBeLessThanOrEqual(lo);
      expect(t[t.length-1]).toBeGreaterThanOrEqual(hi);
      expect(t.length).toBeGreaterThan(1);
      expect(t.length).toBeLessThan(8);
    }
  });
  it('smooths a line without going past its points', () => {
    const path = smoothPath([[0,10],[1,0],[2,0],[3,50],[4,49]]);
    const ys = [...path.matchAll(/(-?[\d.e-]+) (-?[\d.e-]+)/g)].map(m=>Number(m[2]));
    expect(Math.min(...ys)).toBeGreaterThanOrEqual(0);
    expect(Math.max(...ys)).toBeLessThanOrEqual(50);
    expect(smoothPath([])).toBe('');
    expect(smoothPath([[5,5]])).toBe('M5 5');
  });
});
