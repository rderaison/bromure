// The words a copy into a machine shows (the Mac's UploadRow): its row's end,
// its tooltip, its stop.

import type { UploadJob, UploadSnapshot } from '../../core/remote/uploadQueue';
import { fileBytes } from './util';

/** "3 min left", "less than a minute left", "1 h 20 min left". */
export function timeLeft(seconds: number): string {
  if (seconds < 60) return 'less than a minute left';
  const m = Math.round(seconds / 60);
  if (m < 60) return `${m} min left`;
  const h = Math.floor(m / 60), r = m % 60;
  return r ? `${h} h ${r} min left` : `${h} h left`;
}

/** Whole percent, never 100 before it's done. */
export function percent(s: UploadSnapshot): number {
  if (s.total <= 0) return s.phase === 'done' ? 100 : 0;
  const p = Math.floor((s.sent / s.total) * 100);
  return s.phase === 'done' ? 100 : Math.min(99, Math.max(0, p));
}

/** "1.2 GB of 20 GB · 3 min left", and what it waits for. */
export function uploadTooltip(job: UploadJob, s: UploadSnapshot = job.snapshot()): string {
  const of = `${fileBytes(s.sent)} of ${fileBytes(s.total)}`;
  switch (s.phase) {
    case 'queued': return `Waiting for the copies before it · ${fileBytes(s.total)}`;
    case 'waiting': if (s.starting && s.sent === 0) return 'Starting the workspace…';
      return `Connection lost: it goes on once the machine answers again · ${of}`;
    case 'finishing': return job.target.isDir ? `Unpacking “${job.name}”…` : `Finishing “${job.name}”…`;
    case 'failed': return s.error ?? 'The copy failed.';
    default: {
      if (s.starting && s.sent === 0) return 'Starting the workspace…';
      const left = job.secondsLeft();
      return left == null ? of : `${of} · ${timeLeft(left)}`;
    }
  }
}

export const STOP_COPYING = 'Stop Copying';
