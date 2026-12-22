import { expect, test } from 'vitest';
import { folderNotice } from '../src/features/editor/model';

test('a read-only folder is said when the shared folders changed', () => {
  const r = { ok: true, notices: ['“/srv/p” is read-only on this server'] };
  expect(folderNotice(r, undefined, ['/srv/p'])).toBe('“/srv/p” is read-only on this server');
  expect(folderNotice(r, [], ['/srv/p'])).toContain('/srv/p');
  expect(folderNotice(r, ['/srv/p'], ['/srv/p'])).toBeNull();
  expect(folderNotice({ ok: true }, [], ['/srv/p'])).toBeNull();
  expect(folderNotice({ ok: true, notices: 'x' }, [], ['/srv/p'])).toBeNull();
});
