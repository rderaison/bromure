import { describe, it, expect } from 'vitest';
import {
  chosenFolder, folderError, folderErrorText, latestOnly, listHostFolders, parseListing, requestPath, visibleFolders,
  type HostFolderListing,
} from '../src/features/editor/folders/hostFolders';

const home: HostFolderListing = { path: '/home/u', home: '/home/u', confined: true, truncated: false,
  folders: [{ name: 'Projects', path: '/home/u/Projects' }, { name: '.config', path: '/home/u/.config' }] };

describe('GET /host-folders', () => {
  it('no folder is the home folder; a path is percent-encoded as the Mac does', () => {
    expect(requestPath()).toBe('/host-folders');
    expect(requestPath(null)).toBe('/host-folders');
    expect(requestPath('/home/u/My Projects')).toBe('/host-folders?path=/home/u/My%20Projects');
    expect(requestPath('/srv/a&b=c?#%')).toBe('/host-folders?path=/srv/a%26b%3Dc%3F%23%25');
    expect(requestPath('/home/u/Café')).toBe('/host-folders?path=/home/u/Caf%C3%A9');
    expect(requestPath('/a-b_c.d~e')).toBe('/host-folders?path=/a-b_c.d~e');
  });

  it('reads a listing; no parent means no way up', () => {
    const l = parseListing({ path: '/home/u', home: '/home/u', confined: true, truncated: true, folders: [{ name: 'a', path: '/home/u/a' }, { name: 3 }] })!;
    expect(l.parent).toBeUndefined();
    expect(l.truncated).toBe(true);
    expect(l.folders).toEqual([{ name: 'a', path: '/home/u/a' }]);
    expect(parseListing({ path: '/x', parent: '/', folders: [] })?.parent).toBe('/');
    expect(parseListing({ error: 'nope' })).toBeNull();
  });

  it('reads refusals by code; a 404 without one is an older server', () => {
    expect(folderError(403, { code: 'outside', error: 'x' })).toEqual({ kind: 'outside' });
    expect(folderError(404, { code: 'missing', error: 'x' })).toEqual({ kind: 'missing' });
    expect(folderError(403, { code: 'unreadable' })).toEqual({ kind: 'unreadable' });
    expect(folderError(404, {})).toEqual({ kind: 'unsupported' });
    expect(folderError(404, { error: 'Not found' })).toEqual({ kind: 'unsupported' });
    expect(folderError(400, { code: 'invalid', error: 'The folder’s path must be a full one.' })).toEqual({ kind: 'other', text: 'The folder’s path must be a full one.' });
    expect(folderErrorText({ kind: 'unsupported' }, 'ark')).toContain('type the folder’s full path');
  });

  it('a request that never answers is noAnswer', async () => {
    await expect(listHostFolders(async () => { throw new Error('closed'); })).rejects.toEqual({ kind: 'noAnswer' });
    await expect(listHostFolders(async (_p, into) => { into.status = 404; return {}; })).rejects.toEqual({ kind: 'unsupported' });
    await expect(listHostFolders(async (p, into) => { into.status = 200; return { ...home, path: p }; }, '/x')).resolves.toMatchObject({ path: '/host-folders?path=/x' });
  });
});

describe('the picker', () => {
  it('hidden folders are behind the toggle', () => {
    expect(visibleFolders(home, false).map(f => f.name)).toEqual(['Projects']);
    expect(visibleFolders(home, true).map(f => f.name)).toEqual(['Projects', '.config']);
  });

  it('Add adds the selected folder, else the open one', () => {
    const s = { listing: home, error: null, loading: false, selection: null, typed: '/home/u' };
    expect(chosenFolder(s)).toBe('/home/u');
    expect(chosenFolder({ ...s, selection: '/home/u/Projects' })).toBe('/home/u/Projects');
  });

  it('Add is off while loading and on an error, but an older server takes a typed full path', () => {
    const s = { listing: home, error: null, loading: false, selection: null, typed: '/home/u' };
    expect(chosenFolder({ ...s, loading: true })).toBeNull();
    expect(chosenFolder({ ...s, error: { kind: 'missing' } })).toBeNull();
    expect(chosenFolder({ ...s, listing: null })).toBeNull();
    expect(chosenFolder({ ...s, error: { kind: 'unsupported' }, typed: '  /srv/app ' })).toBe('/srv/app');
    expect(chosenFolder({ ...s, error: { kind: 'unsupported' }, typed: 'srv/app' })).toBeNull();
  });

  it('a slow answer never replaces a newer one', async () => {
    const asks = latestOnly(); const got: string[] = [];
    let slow!: (v: string) => void, fast!: (v: string) => void;
    asks.run(() => new Promise<string>(r => { slow = r; }), v => got.push(v), () => got.push('err'));
    asks.run(() => new Promise<string>(r => { fast = r; }), v => got.push(v), () => got.push('err'));
    fast('new'); await Promise.resolve(); slow('old'); await new Promise(r => setTimeout(r, 0));
    expect(got).toEqual(['new']);
    asks.run(() => Promise.reject(new Error('x')), () => got.push('?'), () => got.push('err'));
    asks.cancel(); await new Promise(r => setTimeout(r, 0));
    expect(got).toEqual(['new']);
  });
});
