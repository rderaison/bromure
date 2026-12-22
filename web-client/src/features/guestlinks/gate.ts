// Pages a workspace's guest asks to open, relayed by a server with no screen
// of its own (a Linux server's /state.guestLinks) — port of GuestURLGate
// (GuestURLGate.swift: relayedDisposition / opensInRealBrowser /
// hostIsLocalOrPrivate) and of the "Open a Page from the Workspace?" alert
// (ACAppDelegate.guestURLOpenAlert). No React here, so the rules can be tested.
//
// The host is read by WHATWG `URL`, the very parser the browser that opens the
// page uses: every IPv4 spelling (`127.1`, `0x7f000001`, `2130706433`) comes
// out dotted, UTS #46 / percent-encoded dots are mapped, and a host the parser
// refuses throws — the Swift gate re-implements exactly that parser.

export type Disposition = 'refuse' | 'ask';

/** A relayed page is never opened unasked: a sign-in-shaped link here didn't
 *  come through the sign-in flow (that one arrives as `pendingRegistration`). */
export function relayedDisposition(raw: string): Disposition {
  return opensInRealBrowser(raw) ? 'ask' : 'refuse';
}

/** http(s) with a PUBLIC host. Necessary, not sufficient (hence the ask). */
export function opensInRealBrowser(raw: string): boolean {
  let u: URL;
  try { u = new URL(raw); } catch { return false; }
  if (u.protocol !== 'http:' && u.protocol !== 'https:') return false;
  // No user name or password: a long, trusted-looking one pushes the real
  // host out of the ask (Finding CWE-451, "Guest link confirmation can hide
  // the destination host").
  if (u.username || u.password) return false;
  if (!u.hostname) return false;
  // No longer than a DNS name can be: a huge one, shown in full, could
  // still bury its real domain below the sheet's fold. 253 characters, not
  // counting the optional root dot ("example.com.").
  if (u.hostname.replace(/\.$/, '').length > 253) return false;
  return !hostIsLocalOrPrivate(u.hostname);
}

function ipv4IsLocalOrPrivate(a: number[]): boolean {
  const [x, y] = a;
  return x === 0 || x === 127 || x === 10
    || (x === 172 && y >= 16 && y <= 31)
    || (x === 192 && y === 168)
    || (x === 169 && y === 254)
    || (x === 100 && y >= 64 && y <= 127);
}

/** 16 bytes of an IPv6 literal as `URL` serializes it (compressed, maybe with
 *  a dotted v4 tail), or null. */
export function parseIPv6(h: string): number[] | null {
  if (!h.includes(':')) return null;
  let s = h, tail: number[] = [];
  const v4 = /(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(s);
  if (v4) {
    tail = v4.slice(1).map(Number);
    if (tail.some(n => n > 255)) return null;
    s = s.slice(0, v4.index) + '0:0';
  }
  const halves = s.split('::');
  if (halves.length > 2) return null;
  const groups = (p: string) => (p ? p.split(':') : []);
  const head = groups(halves[0]), rest = halves.length === 2 ? groups(halves[1]) : [];
  const fill = 8 - head.length - rest.length;
  if (halves.length === 1 ? fill !== 0 : fill < 0) return null;
  const all = [...head, ...Array(Math.max(0, fill)).fill('0'), ...rest];
  const bytes: number[] = [];
  for (const g of all) {
    if (!/^[0-9a-f]{1,4}$/i.test(g)) return null;
    const n = parseInt(g, 16);
    bytes.push(n >> 8, n & 0xff);
  }
  if (v4) bytes.splice(12, 4, ...tail);
  return bytes.length === 16 ? bytes : null;
}

/** Loopback, RFC 1918, CGNAT, link-local, IPv6 loopback / ULA / link-local,
 *  v4-mapped private, `localhost` / `.localhost` / `.local` names. */
export function hostIsLocalOrPrivate(hostname: string): boolean {
  let h = hostname.toLowerCase();
  if (h.startsWith('[') && h.endsWith(']')) h = h.slice(1, -1);
  if (h.endsWith('.')) h = h.slice(0, -1);
  if (!h) return true;
  if (h === 'localhost' || h.endsWith('.localhost')) return true;
  if (h === 'local' || h.endsWith('.local')) return true;
  const v4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(h);
  if (v4) return ipv4IsLocalOrPrivate(v4.slice(1).map(Number));
  const b = parseIPv6(h);
  if (b) {
    if (b.every(x => x === 0)) return true;                                   // ::
    if (b.slice(0, 15).every(x => x === 0) && b[15] === 1) return true;       // ::1
    if (b[0] === 0xfe && (b[1] & 0xc0) === 0x80) return true;                 // fe80::/10
    if ((b[0] & 0xfe) === 0xfc) return true;                                  // fc00::/7
    if (b.slice(0, 10).every(x => x === 0) && b[10] === 0xff && b[11] === 0xff) return ipv4IsLocalOrPrivate(b.slice(12));
    return false;
  }
  if (h.includes(':')) return true;   // an IPv6 spelling we can't read: refused
  return false;                       // a public DNS name
}

/** The URL as the ask shows it (GuestURLGate.shownInAsk): scheme and host
 *  (with port) always in full, only the path, query and fragment cut past
 *  `limit` characters with "…", so the destination can't be pushed out of
 *  view (Finding CWE-451). */
export function shownInAsk(url: string, limit = 400): string {
  const cut = (s: string) => [...s].length > limit ? [...s].slice(0, limit).join('') + '…' : s;
  // As the browser will read it (`\` is `/`, tabs and newlines go), so the
  // host on show is the one it opens.
  try {
    const u = new URL(url);
    if ((u.protocol === 'http:' || u.protocol === 'https:') && !u.username && !u.password) {
      // Spelled as it parses: shown as sent. Otherwise as the browser reads it.
      const next = url.charAt(u.origin.length);
      if (url.startsWith(u.origin) && (next === '' || '/?#'.includes(next))) return u.origin + cut(url.slice(u.origin.length));
      return u.origin + cut(u.href.slice(u.origin.length));
    }
  } catch { /* not a URL: cut as it is */ }
  const scheme = url.indexOf('://');
  if (scheme < 0) return cut(url);
  const end = url.slice(scheme + 3).search(/[/?#]/);
  if (end < 0) return url;
  const at = scheme + 3 + end;
  return url.slice(0, at) + cut(url.slice(at));
}

/** The alert's text (guestURLOpenAlert): the host in full, the rest cut past
 *  400 characters with "…". */
export function guestLinkMessage(url: string, workspace?: string | null): string {
  const shown = shownInAsk(url);
  return workspace
    ? `Something in “${workspace}” wants to open this page in your browser:\n\n${shown}\n\nOpen it only if you expect it: a page can lead your browser to services on this Mac or your network.`
    : `Something in a workspace wants to open this page in your browser:\n\n${shown}\n\nOpen it only if you expect it: a page can lead your browser to services on this Mac or your network.`;
}

export const GUEST_LINK_TITLE = 'Open a Page from the Workspace?';
/** Sheets asked about at once (the rest wait for room). */
export const MAX_OPEN = 3;
/** "Open in Browser" stays disabled this long after the sheet is up. */
export const OPEN_DELAY_MS = 1000;

export interface GuestLink { id: string; url: string; workspace?: string }

/** applyGuestLinks: which links to refuse (told done at once), which to show
 *  (up to MAX_OPEN asked about), which to take down (handled elsewhere). */
export class GuestLinkQueue {
  /** Being asked about, oldest first (the first one is the sheet on show). */
  open: GuestLink[] = [];
  private handled = new Set<string>();

  constructor(private done: (id: string) => void) {}

  /** One /state snapshot. Returns whether `open` changed. */
  apply(links: unknown, doneIDs: unknown): boolean {
    const rows = (Array.isArray(links) ? links : []).filter((r: any) => typeof r?.id === 'string' && r.id && typeof r.url === 'string');
    const current = new Set(rows.map((r: any) => r.id as string));
    for (const id of [...this.handled]) if (!current.has(id) && !this.open.some(l => l.id === id)) this.handled.delete(id);
    const before = this.open;
    // Taken down only when another client handled it (never because the
    // server dropped it: the next one would land under the pointer).
    const gone = new Set(Array.isArray(doneIDs) ? doneIDs.filter((x): x is string => typeof x === 'string') : []);
    let open = this.open.filter(l => !gone.has(l.id));
    for (const r of rows as any[]) {
      if (this.handled.has(r.id)) continue;
      if (relayedDisposition(r.url) === 'refuse') {
        this.handled.add(r.id);
        console.info('guest link: refused a page with a local/private host');
        this.done(r.id);
        continue;
      }
      if (open.length >= MAX_OPEN) continue;   // waits for room, not marked handled
      this.handled.add(r.id);
      open = [...open, { id: r.id, url: r.url, workspace: typeof r.workspace === 'string' && r.workspace ? r.workspace : undefined }];
    }
    const changed = open.length !== before.length || open.some((l, i) => l !== before[i]);
    this.open = changed ? open : before;
    return changed;
  }

  /** The user answered the sheet for `id`: told back so every client drops it. */
  answer(id: string): boolean {
    if (!this.open.some(l => l.id === id)) return false;
    this.open = this.open.filter(l => l.id !== id);
    this.done(id);
    return true;
  }
}
