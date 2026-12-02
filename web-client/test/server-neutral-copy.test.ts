import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';

// The client reaches Linux servers as well as Macs, but the connect screen,
// the reconnect veil, the pairing prompt and the new-session text said
// "Mirror another Mac", "the remote Mac", "nothing on your Mac": wrong on a
// Linux server. Their copy is server-neutral now; a Mac is named only where
// a line tells the two apart.

const FILES = [
  'src/features/connect/ConnectScreen.tsx',
  'src/features/connect/ReconnectingVeil.tsx',
  'src/features/connect/TrustPrompts.tsx',
  'src/features/connect/account.ts',
  'src/features/newsession/NewSessionView.tsx',
  'src/features/editor/categories/Resources.tsx',
  'src/features/editor/categories/Credentials.tsx',
  'src/features/editor/categories/CredentialsEditors.tsx',
  'src/features/editor/categories/ModelsShared.tsx',
  'src/features/security/SecurityWindow.tsx',
  'src/core/remote/chunkedWrite.ts',
];

/** Lines that name a Mac on purpose: this device's own name (account.ts),
 *  the new-session text when this device is a Mac (`isMac`), a Mac's own
 *  setting next to the command both platforms take, and the Mac app's
 *  editor a feature lives in. */
const ALLOWED = [
  /\/Mac OS X\/\.test\(ua\)/,
  /on the server\. Nothing on your Mac is touched\.'$/,
  /\{isMac \? '[^']*on the server[^']*your Mac[^']*' : '[^']*on the server[^']*'\}/,
  /\(on a Mac server, Preferences → Remote Access shows it; on a Linux server, ask its admin\)/,
  /bromure-ac remote enable\\`, or Preferences → Remote Access on a Mac/,
  /in the Mac app's editor; not available in this client yet/,
];

describe('server-neutral copy on the connect paths', () => {
  for (const f of FILES) {
    it(`${path.basename(f)} doesn't assume the server is a Mac`, () => {
      const lines = fs.readFileSync(path.join(__dirname, '..', f), 'utf8').split('\n');
      const hits = lines
        .filter(l => !/^\s*(\/\/|\*|\/\*|\{\/\*)/.test(l))
        .filter(l => /\bMac\b/.test(l) && !ALLOWED.some(a => a.test(l)));
      expect(hits).toEqual([]);
    });
  }
});
