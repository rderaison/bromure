import { describe, it, expect } from 'vitest';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { download, sweepDownloads, type Fetch } from '../electron/updater';

// An update's installer outlives the app that downloaded it, so that run
// can't delete it: later runs do, or every release would leave one behind.
describe('Windows updater: old downloads', () => {
  const serve = (body: string): Fetch => async () => new Response(body, { status: 200 });
  const rel = (body: string) => ({ version: '1.2.3', url: 'https://dl.bromure.io/x-setup.exe', sha256: createHash('sha256').update(body).digest('hex') });
  const scratch = () => fs.mkdtempSync(path.join(os.tmpdir(), 'updater-sweep-'));
  const left = (tmp: string) => fs.readdirSync(tmp).filter(n => n.startsWith('bromure-client-update-'));

  it('removes what earlier updates left, and only that', () => {
    const tmp = scratch();
    try {
      for (const n of ['bromure-client-update-aaaaaa', 'bromure-client-update-bbbbbb']) {
        fs.mkdirSync(path.join(tmp, n));
        fs.writeFileSync(path.join(tmp, n, 'BromureClient-setup.exe'), 'old installer');
      }
      fs.mkdirSync(path.join(tmp, 'someone-elses-folder'));
      fs.writeFileSync(path.join(tmp, 'bromure-client-update-a-file'), 'not a download folder');
      expect(sweepDownloads(tmp)).toBe(2);
      expect(fs.readdirSync(tmp).sort()).toEqual(['bromure-client-update-a-file', 'someone-elses-folder']);
      expect(sweepDownloads(tmp)).toBe(0);
      expect(sweepDownloads(path.join(tmp, 'no-such-folder'))).toBe(0);
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  });

  it('keeps the installer this run downloaded, and replaces the one before it', async () => {
    const tmp = scratch();
    try {
      fs.mkdirSync(path.join(tmp, 'bromure-client-update-previous'));
      fs.writeFileSync(path.join(tmp, 'bromure-client-update-previous', 'BromureClient-setup.exe'), 'last release');
      const exe = await download(rel('this release'), serve('this release'), tmp);
      // The download swept the earlier one; its own is about to be run.
      expect(left(tmp)).toEqual([path.basename(path.dirname(exe))]);
      expect(sweepDownloads(tmp)).toBe(0);
      expect(fs.readFileSync(exe, 'utf8')).toBe('this release');
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  });

  it('a failed download leaves nothing, now or later', async () => {
    const tmp = scratch();
    try {
      await expect(download(rel('expected'), serve('something else'), tmp)).rejects.toThrow(/SHA-256 mismatch/);
      expect(left(tmp)).toEqual([]);
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  });

  // Windows keeps a running program's file: the folder goes at a later call.
  it.runIf(process.platform === 'win32')('leaves an installer that is still running for later', async () => {
    const tmp = scratch();
    const dir = path.join(tmp, 'bromure-client-update-running');
    fs.mkdirSync(dir);
    const exe = path.join(dir, 'BromureClient-setup.exe');
    fs.copyFileSync(path.join(process.env.SystemRoot ?? 'C:\\Windows', 'System32', 'ping.exe'), exe);
    const { spawn } = await import('node:child_process');
    const child = spawn(exe, ['-n', '30', '127.0.0.1'], { stdio: 'ignore' });
    try {
      await new Promise(r => child.once('spawn', r));
      expect(sweepDownloads(tmp)).toBe(0);
      expect(fs.existsSync(exe)).toBe(true);
    } finally {
      const exited = new Promise(r => child.once('exit', r));
      child.kill(); await exited;
    }
    try {
      // (the image can stay mapped a moment after exit)
      let gone = 0;
      for (let i = 0; i < 50 && !gone; i++) { gone = sweepDownloads(tmp); if (!gone) await new Promise(r => setTimeout(r, 100)); }
      expect(gone).toBe(1);
      expect(left(tmp)).toEqual([]);
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  }, 30_000);
});
