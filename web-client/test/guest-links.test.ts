import { describe, it, expect } from 'vitest';
import { GuestLinkQueue, guestLinkMessage, hostIsLocalOrPrivate, parseIPv6, relayedDisposition, shownInAsk } from '../src/features/guestlinks/gate';

describe('GuestURLGate.relayedDisposition (a Linux server\'s guestLinks)', () => {
  it('asks about every public http(s) page, sign-in pages included', () => {
    expect(relayedDisposition('https://example.com/x')).toBe('ask');
    expect(relayedDisposition('http://example.com')).toBe('ask');
    expect(relayedDisposition('https://auth.openai.com/codex/device')).toBe('ask');
    expect(relayedDisposition('https://8.8.8.8/')).toBe('ask');
    expect(relayedDisposition('https://[2001:4860::1]/')).toBe('ask');
  });
  it('refuses other schemes and local or private hosts, in every spelling a browser reads', () => {
    for (const u of [
      'file:///etc/passwd', 'smb://server/share', 'javascript:alert(1)', 'not a url',
      'http://localhost:8080/', 'http://LOCALHOST./', 'http://app.localhost/', 'http://printer.local/',
      'http://127.0.0.1/', 'http://127.1/', 'http://0x7f000001/', 'http://2130706433/', 'http://0/', 'http://0x/',
      'http://10.1.2.3/', 'http://172.16.0.1/', 'http://172.31.255.255/', 'http://192.168.1.1/', 'http://169.254.169.254/',
      'http://100.64.0.1/', 'http://[::1]/', 'http://[::]/', 'http://[fe80::1]/', 'http://[fd00::1]/',
      'http://[::ffff:127.0.0.1]/', 'http://[::ffff:192.168.0.1]/', 'http://127%E3%80%820%E3%80%820%E3%80%821/',
    ]) expect(relayedDisposition(u), u).toBe('refuse');
  });
  it('refuses a page carrying a user name or password, which can push the real host out of the ask (CWE-451)', () => {
    for (const u of [
      'https://accounts.google.com' + 'x'.repeat(500) + '@evil.example/',
      'https://user@example.com/', 'https://user:pw@example.com/', 'https://:pw@example.com/',
      'HTTP://a%40b@example.com/',
    ]) expect(relayedDisposition(u), u.slice(0, 40)).toBe('refuse');
  });
  it('keeps public neighbours of private ranges', () => {
    expect(hostIsLocalOrPrivate('172.32.0.1')).toBe(false);
    expect(hostIsLocalOrPrivate('100.128.0.1')).toBe(false);
    expect(hostIsLocalOrPrivate('[::ffff:8.8.8.8]')).toBe(false);
  });
  it('reads compressed IPv6', () => {
    expect(parseIPv6('::1')).toEqual([...Array(15).fill(0), 1]);
    expect(parseIPv6('::ffff:7f00:1')?.slice(10)).toEqual([0xff, 0xff, 127, 0, 0, 1]);
    expect(parseIPv6('1:2:3')).toBeNull();
  });
});

describe('guestURLOpenAlert text', () => {
  it('names the workspace, or not', () => {
    expect(guestLinkMessage('https://e.com', 'Alpha')).toBe('Something in “Alpha” wants to open this page in your browser:\n\nhttps://e.com\n\nOpen it only if you expect it: a page can lead your browser to services on this Mac or your network.');
    expect(guestLinkMessage('https://e.com')).toMatch(/^Something in a workspace wants to open this page in your browser:\n\nhttps:\/\/e\.com\n\n/);
  });
  it('cuts what follows the host past 400 characters', () => {
    const long = 'https://e.com/' + 'a'.repeat(500);
    expect(guestLinkMessage(long)).toContain('https://e.com/' + 'a'.repeat(399) + '…\n\n');
  });
  it('always shows the host in full; only the path, query and fragment are cut (CWE-451)', () => {
    const host = 'https://' + 'a'.repeat(60) + '.' + 'b'.repeat(60) + '.' + 'c'.repeat(60) + '.' + 'd'.repeat(50) + '.evil.example:8443';
    const shown = shownInAsk(host + '/' + 'p'.repeat(600) + '?q=1#f');
    expect(shown.startsWith(host + '/')).toBe(true);
    expect(shown).toBe(host + '/' + 'p'.repeat(399) + '…');
    expect(shownInAsk(host)).toBe(host);
    // The host the browser opens, not a raw spelling of one.
    expect(shownInAsk('https://evil.example\\@trusted.example/x')).toBe('https://evil.example/@trusted.example/x');
    expect(shownInAsk('https://@evil.example/')).toBe('https://evil.example/');
    // A name longer than DNS allows isn't asked about at all.
    expect(relayedDisposition('https://' + 'a.'.repeat(130) + 'evil.example/')).toBe('refuse');
    expect(relayedDisposition(host + '/')).toBe('ask');
    // Finding CWE-193, "Guest links silently discard maximum-length DNS names
    // with a trailing dot": the optional root dot isn't part of the 253.
    const longest = ['a'.repeat(63), 'b'.repeat(63), 'c'.repeat(63), 'd'.repeat(57), 'com'].join('.');
    expect(longest.length).toBe(253);
    expect(relayedDisposition('https://' + longest + '/')).toBe('ask');
    expect(relayedDisposition('https://' + longest + './')).toBe('ask');
    expect(relayedDisposition('https://' + longest.replace('com', 'coms') + '/')).toBe('refuse');
    expect(relayedDisposition('https://' + longest.replace('com', 'coms') + './')).toBe('refuse');
    expect(shownInAsk('https://e.com?' + 'q'.repeat(500))).toBe('https://e.com?' + 'q'.repeat(399) + '…');
    expect(shownInAsk('https://e.com/short')).toBe('https://e.com/short');
    expect(guestLinkMessage(host + '/x')).toContain('\n\n' + host + '/x\n\n');
  });
});

describe('applyGuestLinks', () => {
  const link = (id: string, url = `https://e.com/${id}`, workspace?: string) => ({ id, url, workspace });
  it('refuses private pages at once, asks about up to 3, the rest wait', () => {
    const done: string[] = [];
    const q = new GuestLinkQueue(id => done.push(id));
    q.apply([link('p', 'http://192.168.0.1/'), link('a'), link('b'), link('c'), link('d')], []);
    expect(done).toEqual(['p']);
    expect(q.open.map(l => l.id)).toEqual(['a', 'b', 'c']);
    // Answered: told back, and the waiting one gets its turn.
    q.answer('a');
    expect(done).toEqual(['p', 'a']);
    q.apply([link('b'), link('c'), link('d')], []);
    expect(q.open.map(l => l.id)).toEqual(['b', 'c', 'd']);
  });
  it('takes a sheet down only when another client handled it, never re-asks', () => {
    const done: string[] = [];
    const q = new GuestLinkQueue(id => done.push(id));
    q.apply([link('a', undefined, 'Alpha'), link('b')], []);
    expect(q.open[0].workspace).toBe('Alpha');
    // The server dropped it from the list: the sheet stays up.
    expect(q.apply([link('b')], [])).toBe(false);
    expect(q.open.map(l => l.id)).toEqual(['a', 'b']);
    // Handled elsewhere: taken down, not told back again.
    expect(q.apply([], ['b'])).toBe(true);
    expect(q.open.map(l => l.id)).toEqual(['a']);
    expect(done).toEqual([]);
    // Seen again in a later snapshot: not shown twice.
    q.apply([link('a')], []);
    expect(q.open.map(l => l.id)).toEqual(['a']);
  });
});
