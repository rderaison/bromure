// Home folder size (Resources): ProfileEditorView.HomeSizeBounds,
// `homeSetting` and `minHomeGB`. Before the home image exists (a new
// workspace, or one whose home was erased) any size from 8 GB up to 1 TB;
// once it exists, from its current size up: the image only grows.

import type { StorageInfo } from './ctx';

/** Smallest home a workspace can be created with, GiB (SessionDisk's clamp). */
export const MIN_HOME_GB = 8;
export const MAX_HOME_GB = 1024;

/** The existing home image's size in GiB, or null when there is none yet. */
export function existingHomeGB(s: StorageInfo | null | undefined): number | null {
  return s && s.homeCapacity > 0 ? Math.floor(s.homeCapacity / 2 ** 30) : null;
}

/** The size field's numbers: `current` (the image's size, or the default
 *  before it exists) and the `floor` it can't go below. */
export function homeBounds(existingGB: number | null, defaultGB: number) {
  const current = existingGB ?? defaultGB;
  const floor = existingGB ?? MIN_HOME_GB;
  return {
    current, floor,
    /** What the field shows for a stored setting (nil = the default). */
    shown: (setting: number | null) => setting != null ? Math.max(setting, floor) : current,
    /** What a typed or stepped value becomes (null = keep following the default). */
    setting: (value: number, saved: number | null): number | null => {
      const gb = Math.min(MAX_HOME_GB, Math.max(floor, value));
      return gb === current && saved == null ? null : gb;
    },
  };
}

/** `setting` held to an existing image of `existingGB` (null = none yet):
 *  a setting below it is raised to its size. */
export function homeSetting(setting: number | null, existingGB: number | null, saved: number | null): number | null {
  if (existingGB == null || setting == null || setting >= existingGB) return setting;
  return homeBounds(existingGB, existingGB).setting(setting, saved);
}
