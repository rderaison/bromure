import { describe, it, expect, afterAll } from 'vitest';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
// @ts-expect-error plain .mjs build helper, no types
import { buildDefines } from '../electron/buildInfo.mjs';

describe('About box build info', () => {
  it('bakes the version and the Jenkins build number', () => {
    expect(buildDefines('5.6.0', { BUILD_NUMBER: '412' })).toEqual({
      __BROMURE_VERSION__: '"5.6.0"', __BROMURE_BUILD_ID__: '"412"' });
  });
  it('prefers BROMURE_BUILD_ID, and a local build has none', () => {
    expect(buildDefines('5.6.0', { BUILD_NUMBER: '412', BROMURE_BUILD_ID: 'r7' }).__BROMURE_BUILD_ID__).toBe('"r7"');
    expect(buildDefines('5.6.0', {}).__BROMURE_BUILD_ID__).toBe('""');
  });
  it('drops a build id that is not a plain identifier', () => {
    expect(buildDefines('5.6.0', { BUILD_NUMBER: '1"; alert(1); "' }).__BROMURE_BUILD_ID__).toBe('""');
  });
  // Rebuilt without a build id afterwards: a later package step mustn't ship 9876.
  const env = (extra: Record<string, string>) => {
    const e: Record<string, string | undefined> = { ...process.env, ...extra };
    delete e.BROMURE_BUILD_ID; if (!extra.BUILD_NUMBER) delete e.BUILD_NUMBER;
    return e as NodeJS.ProcessEnv;
  };
  afterAll(() => { execFileSync('node', ['electron/build.mjs'], { env: env({}) }); });
  it('the built preload carries them', () => {
    execFileSync('node', ['electron/build.mjs'], { env: env({ BUILD_NUMBER: '9876' }) });
    const pre = readFileSync('dist-electron/preload.cjs', 'utf8');
    const { version } = JSON.parse(readFileSync('package.json', 'utf8'));
    expect(pre).toContain(`appVersion: "${version}"`);
    expect(pre).toContain('buildID: "9876"');
    expect(pre).not.toContain('__BROMURE_');
  });
});
