import { describe, it, expect } from 'vitest';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { authenticode, check, download, downloadVerified, feedURL, newer, pickRelease, verifyPublisher, DEFAULT_FEED, FEED_ENV, type Fetch, type Signature, type SignatureOf } from '../electron/updater';

const FEED = 'https://dl.bromure.io/releases-client-windows/latest.json';
const sha = (s: string) => createHash('sha256').update(s).digest('hex');
const feed = (over: Record<string, unknown> = {}) => ({
  version: '1.2.3',
  url: 'https://dl.bromure.io/releases-client-windows/BromureClient-1.2.3-x64-setup.exe', sha256: sha('x64'),
  arm64: { url: 'https://dl.bromure.io/releases-client-windows/BromureClient-1.2.3-arm64-setup.exe', sha256: sha('arm64') },
  ...over,
});
const serve = (body: string | Uint8Array, status = 200): Fetch => async () => new Response(body as BodyInit, { status });

describe('Windows updater', () => {
  it('compares dotted versions numerically', () => {
    expect(newer('1.10.0', '1.9.2')).toBe(true);
    expect(newer('1.2.3', '1.2.3')).toBe(false);
    expect(newer('1.2', '1.2.0')).toBe(false);
    expect(newer('1.2.3', '1.3.0')).toBe(false);
    expect(newer('v2.0.0', '1.99.99')).toBe(true);
    expect(newer('1.0.0', '')).toBe(false);
  });

  it('picks this architecture’s installer', () => {
    expect(pickRelease(feed(), 'x64', '1.2.2', FEED)).toEqual({ version: '1.2.3', url: feed().url, sha256: sha('x64') });
    expect(pickRelease(feed(), 'arm64', '1.2.2', FEED)).toEqual({ version: '1.2.3', url: feed().arm64.url, sha256: sha('arm64') });
    // No arm64 entry: the x64 installer (it runs under emulation).
    expect(pickRelease(feed({ arm64: undefined }), 'arm64', '1.2.2', FEED)?.sha256).toBe(sha('x64'));
  });

  it('offers nothing when the feed isn’t newer', () => {
    expect(pickRelease(feed(), 'x64', '1.2.3', FEED)).toBeNull();
    expect(pickRelease(feed(), 'x64', '2.0.0', FEED)).toBeNull();
  });

  it('refuses a feed it can’t trust', () => {
    expect(() => pickRelease(null, 'x64', '1.0.0', FEED)).toThrow();
    expect(() => pickRelease(feed({ sha256: 'abc' }), 'x64', '1.0.0', FEED)).toThrow(/incomplete/);
    expect(() => pickRelease(feed({ url: '' }), 'x64', '1.0.0', FEED)).toThrow(/incomplete/);
    expect(() => pickRelease(feed({ version: '1.2.3; calc' }), 'x64', '1.0.0', FEED)).toThrow(/incomplete/);
    expect(() => pickRelease(feed({ url: 'http://dl.bromure.io/x.exe' }), 'x64', '1.0.0', FEED)).toThrow(/https/);
    expect(() => pickRelease(feed({ url: 'https://evil.example/x.exe' }), 'x64', '1.0.0', FEED)).toThrow(/another host/);
    expect(() => pickRelease(feed({ url: 'file:///C:/x.exe' }), 'x64', '1.0.0', FEED)).toThrow();
  });

  it('reads the feed, and an empty override turns updates off', async () => {
    expect(feedURL({})).toBe(DEFAULT_FEED);
    expect(feedURL({ [FEED_ENV]: '' })).toBe('');
    expect(await check('1.0.0', 'x64', serve(JSON.stringify(feed())), FEED)).toMatchObject({ version: '1.2.3' });
    expect(await check('1.2.3', 'x64', serve(JSON.stringify(feed())), FEED)).toBeNull();
    expect(await check('1.0.0', 'x64', async () => { throw new Error('must not fetch'); }, '')).toBeNull();
    await expect(check('1.0.0', 'x64', serve('nope', 404), FEED)).rejects.toThrow(/HTTP 404/);
    await expect(check('1.0.0', 'x64', serve('{'), FEED)).rejects.toThrow();
    await expect(check('1.0.0', 'x64', serve('{}'), 'http://dl.bromure.io/latest.json')).rejects.toThrow(/https/);
  });

  it('downloads the installer and checks its SHA-256', async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'updater-test-'));
    try {
      const rel = { version: '1.2.3', url: feed().url, sha256: sha('the installer') };
      const exe = await download(rel, serve('the installer'), tmp);
      expect(fs.readFileSync(exe, 'utf8')).toBe('the installer');
      expect(path.basename(exe)).toBe('BromureClient-setup.exe');
      fs.rmSync(path.dirname(exe), { recursive: true });
      // Tampered with on the way: refused, and nothing is left to run.
      await expect(download(rel, serve('another installer'), tmp)).rejects.toThrow(/SHA-256 mismatch/);
      await expect(download(rel, serve('gone', 404), tmp)).rejects.toThrow(/HTTP 404/);
      expect(fs.readdirSync(tmp)).toEqual([]);
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  });

  // The feed's SHA-256 comes from the same CDN as the installer: only the
  // publisher's signature tells ours from a replaced one (CWE-347).
  const OURS = 'CN=Bromure, O=Bromure, C=US';
  const signed = (by: Record<string, Signature>): SignatureOf => async f => by[path.basename(f)] ?? { status: 'NotSigned', subject: '' };
  const self = { 'Bromure Client.exe': { status: 'Valid', subject: OURS } };

  it('accepts only an installer signed by this app’s publisher', async () => {
    const ok = signed({ ...self, 'setup.exe': { status: 'Valid', subject: OURS } });
    await expect(verifyPublisher('setup.exe', 'Bromure Client.exe', ok)).resolves.toBeUndefined();
    await expect(verifyPublisher('setup.exe', 'Bromure Client.exe', signed(self))).rejects.toThrow(/isn’t signed/);
    await expect(verifyPublisher('setup.exe', 'Bromure Client.exe',
      signed({ ...self, 'setup.exe': { status: 'Valid', subject: 'CN=Someone Else, O=Evil, C=US' } }))).rejects.toThrow(/another publisher/);
    // Our name on a signature Windows doesn't accept (tampered, untrusted root).
    for (const status of ['HashMismatch', 'NotTrusted', 'UnknownError', '']) {
      await expect(verifyPublisher('setup.exe', 'Bromure Client.exe',
        signed({ ...self, 'setup.exe': { status, subject: OURS } }))).rejects.toThrow(/isn’t signed/);
    }
    // An unsigned app has no publisher to compare with: it doesn't update.
    await expect(verifyPublisher('setup.exe', 'Bromure Client.exe',
      signed({ 'setup.exe': { status: 'Valid', subject: OURS } }))).rejects.toThrow(/this copy/);
    await expect(verifyPublisher('setup.exe', 'Bromure Client.exe',
      signed({ 'Bromure Client.exe': { status: 'Valid', subject: '' }, 'setup.exe': { status: 'Valid', subject: '' } }))).rejects.toThrow(/this copy/);
  });

  it('leaves no installer to run when its signer is wrong, though the SHA-256 matches', async () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'updater-test-'));
    try {
      // What a replaced CDN serves: its own installer and that installer's hash.
      const rel = { version: '1.2.3', url: feed().url, sha256: sha('evil installer') };
      await expect(downloadVerified(rel, serve('evil installer'), 'Bromure Client.exe', signed(self), tmp)).rejects.toThrow(/isn’t signed/);
      await expect(downloadVerified(rel, serve('evil installer'), 'Bromure Client.exe',
        signed({ ...self, 'BromureClient-setup.exe': { status: 'Valid', subject: 'CN=Evil' } }), tmp)).rejects.toThrow(/another publisher/);
      expect(fs.readdirSync(tmp)).toEqual([]);
      const exe = await downloadVerified(rel, serve('evil installer'), 'Bromure Client.exe',
        signed({ ...self, 'BromureClient-setup.exe': { status: 'Valid', subject: OURS } }), tmp);
      expect(fs.existsSync(exe)).toBe(true);
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  });

  // The real check, where there is one: node.exe is Authenticode-signed.
  it.runIf(process.platform === 'win32')('reads real Authenticode signatures', async () => {
    const node = await authenticode(process.execPath);
    expect(node.status).toBe('Valid');
    expect(node.subject).toMatch(/CN=/);
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'updater-test-'));
    try {
      const fake = path.join(tmp, "it's unsigned.exe");
      fs.writeFileSync(fake, 'MZ not really');
      expect((await authenticode(fake)).status).not.toBe('Valid');
      await expect(verifyPublisher(process.execPath, process.execPath)).resolves.toBeUndefined();
      await expect(verifyPublisher(fake, process.execPath)).rejects.toThrow(/isn’t signed/);
      // Validly signed, by someone else (Microsoft).
      const other = path.join(process.env.SystemRoot ?? 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
      await expect(verifyPublisher(other, process.execPath)).rejects.toThrow(/another publisher/);
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  }, 60_000);
});
