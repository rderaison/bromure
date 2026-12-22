// The server's folders, for "Add folder…" in a remote editor: the folders are
// on the machine that runs the VMs, not this device. HostFolders.swift (the
// wire) and HostFolderPicker.swift (the rules).
//   GET /host-folders?path=<folder>; no path is the server's home.
//   200 {path, home, parent?, confined, truncated, folders: [{name, path}]}
//   errors {error, code}: 403 outside | 404 missing | 403 unreadable | 400 invalid

export const ROUTE = '/host-folders';

export interface HostFolder { name: string; path: string }
export interface HostFolderListing {
  path: string; home: string; parent?: string; confined: boolean; truncated: boolean; folders: HostFolder[];
}
/** `unsupported`: an older Bromure there, without the route. */
export type HostFolderError =
  | { kind: 'unsupported' } | { kind: 'outside' } | { kind: 'missing' } | { kind: 'unreadable' }
  | { kind: 'noAnswer' } | { kind: 'other'; text: string };

/** The request for `folder`; none is the home folder. Everything but
 *  unreserved ASCII and "/" is percent-encoded. */
export function requestPath(folder?: string | null): string {
  if (folder == null) return ROUTE;
  const plain = /[A-Za-z0-9\-._~/]/;
  let q = '';
  for (const ch of folder) q += plain.test(ch) ? ch : [...new TextEncoder().encode(ch)].map(b => '%' + b.toString(16).toUpperCase().padStart(2, '0')).join('');
  return `${ROUTE}?path=${q}`;
}

/** A 200's body, or null when it isn't a listing. */
export function parseListing(o: any): HostFolderListing | null {
  if (typeof o?.path !== 'string' || !Array.isArray(o.folders)) return null;
  return {
    path: o.path, home: typeof o.home === 'string' ? o.home : o.path,
    ...(typeof o.parent === 'string' ? { parent: o.parent } : {}),
    confined: o.confined === true, truncated: o.truncated === true,
    folders: o.folders.filter((f: any) => typeof f?.name === 'string' && typeof f?.path === 'string').map((f: any) => ({ name: f.name, path: f.path })),
  };
}

/** A refusal. A 404 without a code is a server from before the route. */
export function folderError(status: number, body: any): HostFolderError {
  switch (body?.code) {
    case 'outside': return { kind: 'outside' };
    case 'missing': return { kind: 'missing' };
    case 'unreadable': return { kind: 'unreadable' };
  }
  if (status === 404) return { kind: 'unsupported' };
  return { kind: 'other', text: typeof body?.error === 'string' && body.error ? body.error : `HTTP ${status}` };
}

export const isHidden = (f: HostFolder) => f.name.startsWith('.');
export const visibleFolders = (l: HostFolderListing | null, showHidden: boolean) =>
  (l?.folders ?? []).filter(f => showHidden || !isHidden(f));

/** What Add adds: the folder selected, else the open one; nothing while
 *  loading or after an error. A server too old to list its folders takes
 *  the path as typed, when it's a full one. */
export function chosenFolder(s: { listing: HostFolderListing | null; error: HostFolderError | null; loading: boolean; selection: string | null; typed: string }): string | null {
  if (s.error?.kind === 'unsupported') {
    const p = s.typed.trim();
    return p.startsWith('/') ? p : null;
  }
  if (s.loading || s.error || !s.listing) return null;
  return s.selection ?? s.listing.path;
}

export function folderErrorText(e: HostFolderError, host: string): string {
  switch (e.kind) {
    case 'unsupported': return `The Bromure on ${host} can’t list its folders yet. Update it, or type the folder’s full path above.`;
    case 'outside': return `${host} only shows folders inside its home folder.`;
    case 'missing': return `There’s no such folder on ${host}.`;
    case 'unreadable': return `Bromure isn’t allowed to read this folder on ${host}.`;
    case 'noAnswer': return `${host} didn’t answer. If it’s a Mac, it may be asking on its screen to allow access to this folder.`;
    case 'other': return e.text;
  }
}

/** One listing from `request` (RemoteHost.request with allowError + statusInto). */
export async function listHostFolders(
  request: (path: string, into: { status?: number }) => Promise<any>, folder?: string | null,
): Promise<HostFolderListing> {
  const into: { status?: number } = {};
  let json: any;
  try { json = await request(requestPath(folder), into); } catch { throw { kind: 'noAnswer' } as HostFolderError; }
  if (into.status === undefined) throw { kind: 'noAnswer' } as HostFolderError;
  const l = into.status === 200 ? parseListing(json) : null;
  if (l) return l;
  throw folderError(into.status, json);
}

/** Asks in turn: each answer is handed on only while no newer ask was made,
 *  so a slow answer never replaces a newer one. `cancel` drops them all. */
export function latestOnly() {
  let turn = 0;
  return {
    run<T>(ask: () => Promise<T>, done: (v: T) => void, failed: (e: unknown) => void) {
      const mine = ++turn;
      ask().then(v => { if (mine === turn) done(v); }, e => { if (mine === turn) failed(e); });
    },
    cancel() { turn++; },
  };
}
