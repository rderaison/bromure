import { describe, it, expect } from 'vitest';
import { MIN_HOME_GB, existingHomeGB, homeBounds, homeSetting } from '../src/features/editor/homeSize';

// ProfileEditorView.HomeSizeBounds / homeSetting (Resources › Home folder size).

describe('home folder size', () => {
  it('before the image exists: 8 GB floor, the server default shown', () => {
    const b = homeBounds(null, 16);
    expect(b.floor).toBe(MIN_HOME_GB);
    expect(b.current).toBe(16);
    expect(b.shown(null)).toBe(16);
    expect(b.setting(8, null)).toBe(8);        // any size from 8 GB
    expect(b.setting(4, null)).toBe(8);        // clamped to the floor
    expect(b.setting(16, null)).toBeNull();    // the default: keep following it
    expect(b.setting(16, 24)).toBe(16);        // …unless a size was saved
    expect(b.setting(4096, null)).toBe(1024);
  });

  it('once the image exists: it can only grow', () => {
    const b = homeBounds(32, 16);
    expect(b.floor).toBe(32);
    expect(b.current).toBe(32);
    expect(b.shown(24)).toBe(32);
    expect(b.setting(16, null)).toBeNull();
    expect(b.setting(40, null)).toBe(40);
  });

  it('measures the image in whole GiB', () => {
    expect(existingHomeGB(null)).toBeNull();
    expect(existingHomeGB({ homeCapacity: 0 } as any)).toBeNull();
    expect(existingHomeGB({ homeCapacity: 32 * 2 ** 30 + 5 } as any)).toBe(32);
  });

  it('a setting below an existing image is raised to it', () => {
    expect(homeSetting(16, 32, null)).toBeNull();   // the image's size, never saved: follow it
    expect(homeSetting(16, 32, 16)).toBe(32);
    expect(homeSetting(48, 32, null)).toBe(48);
    expect(homeSetting(16, null, null)).toBe(16);   // no image yet: kept
    expect(homeSetting(null, 32, null)).toBeNull();
  });
});
