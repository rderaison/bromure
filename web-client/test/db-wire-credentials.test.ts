import { describe, it, expect, vi } from 'vitest';

// posture.ts's hook pulls in the app store (it needs a browser `location`);
// postureOf itself doesn't.
vi.mock('../src/app/store', () => ({ useRemote: () => null }));
import {
  DB_ENGINE_ORDER, dbSharedNames, configuredLocally, dbEffectivePort, dbUsable, modeSlot, newDatabaseEndpoint, setDatabaseField,
} from '../src/features/editor/categories/CredentialsModel';
import { traceTitleURL } from '../src/features/security/trace/title';
import { postureOf } from '../src/features/security/posture';

// Postgres / MySQL credential brokering (main 1ee5613f..ec7ae4d9): a database
// credential can now be a wire-protocol server, brokered by the host's
// database proxy. The editor lists them first, with port / database / TLS /
// connection-URL fields; the Guardrails pane gets their write policy; and an
// older entry or engine this client doesn't know survives an edit untouched.

const pg = (p: Record<string, unknown> = {}) =>
  ({ ...newDatabaseEndpoint('postgres'), host: 'db.example.com', username: 'app', secret: 's3cret', ...p });

describe('Postgres / MySQL endpoints', () => {
  it('are listed first in the editor', () => {
    expect(DB_ENGINE_ORDER.slice(0, 2)).toEqual(['postgres', 'mysql']);
  });

  it('start with the engine\'s variables and "ask before writes"', () => {
    const p = newDatabaseEndpoint('postgres');
    expect(p).toMatchObject({ engine: 'postgres', auth: 'basic', envVars: ['PGPASSWORD'], urlEnvVar: 'DATABASE_URL', guardrail: 'promptOnWrite' });
    const m = newDatabaseEndpoint('mysql');
    expect(m).toMatchObject({ engine: 'mysql', auth: 'basic', envVars: ['MYSQL_PWD'], urlEnvVar: 'DATABASE_URL', guardrail: 'promptOnWrite' });
    // Optional fields start at their default, so they stay out of the JSON.
    for (const k of ['port', 'database', 'tls']) { expect(k in p).toBe(false); expect(k in m).toBe(false); }
    // The HTTPS engines are unchanged.
    expect(newDatabaseEndpoint('clickHouse')).toMatchObject({ auth: 'basic', envVars: [], guardrail: 'off' });
    expect(newDatabaseEndpoint('mongoDataAPI')).toMatchObject({ auth: 'apiKey' });
  });

  // Regression: every new endpoint defaulted to DATABASE_URL; both URLs were
  // exported into the session and the later won, so code meant for the
  // first database reached the second.
  it('a second endpoint gets its own variables, and a clash is flagged', () => {
    const p = newDatabaseEndpoint('postgres');
    const m = newDatabaseEndpoint('mysql', [p]);
    expect(m).toMatchObject({ envVars: ['MYSQL_PWD'], urlEnvVar: 'DATABASE_URL_2' });
    const p2 = newDatabaseEndpoint('postgres', [p, m]);
    expect(p2).toMatchObject({ envVars: [], urlEnvVar: 'DATABASE_URL_3' });
    expect(dbSharedNames(p, [p, m, p2])).toEqual([]);
    const clash = { ...m, urlEnvVar: 'DATABASE_URL' };
    expect(dbSharedNames(clash, [p, clash])).toEqual(['DATABASE_URL']);
    // An HTTPS endpoint's variable counts too; its own URL field doesn't exist.
    const ch = { ...newDatabaseEndpoint('clickHouse'), envVars: ['PGPASSWORD'], urlEnvVar: 'DATABASE_URL' };
    expect(dbSharedNames(ch, [p, ch])).toEqual(['PGPASSWORD']);
  });

  it('use the engine\'s default port unless one is set, and a bad one makes them unusable', () => {
    expect(dbEffectivePort(pg())).toBe(5432);
    expect(dbEffectivePort({ engine: 'mysql' })).toBe(3306);
    expect(dbEffectivePort(pg({ port: 6543 }))).toBe(6543);
    expect(dbEffectivePort(pg({ port: 0 }))).toBeNull();
    expect(dbEffectivePort(pg({ port: 70000 }))).toBeNull();
    expect(dbUsable(pg())).toBe(true);
    expect(dbUsable(pg({ port: 70000 }))).toBe(false);
  });

  it('need a username (HTTPS engines don\'t)', () => {
    expect(dbUsable(pg({ username: '  ' }))).toBe(false);
    expect(dbUsable({ engine: 'mongoDataAPI', host: 'data.mongodb-api.com', secret: 'k', username: '' })).toBe(true);
  });

  it('get a write policy and approval in the Guardrails pane once usable', () => {
    const doc = { httpDatabases: [pg({ id: 'A' }), pg({ id: 'B', username: '' })] };
    expect(configuredLocally(doc)).toEqual(['db:A']);
    expect(modeSlot(doc, { id: 'db:A', kind: 'db', arg: 'A' } as any)).toEqual({ db: 'A' });
  });

  it('editing keeps fields and engines this client doesn\'t know', () => {
    const future = { id: 'F', engine: 'cassandra', host: 'c.example.com', keyspace: 'k', secret: '' };
    const doc: any = { httpDatabases: [pg({ id: 'A', replica: 'r1' }), future] };
    setDatabaseField(doc, 'A', 'host', 'db2.example.com');
    setDatabaseField(doc, 'A', 'port', 6543);
    setDatabaseField(doc, 'A', 'tls', 'preferred');
    expect(doc.httpDatabases[0]).toMatchObject({ host: 'db2.example.com', port: 6543, tls: 'preferred', replica: 'r1' });
    // Back to the default: the key goes, as the Mac encodes it.
    setDatabaseField(doc, 'A', 'tls', 'required', true);
    setDatabaseField(doc, 'A', 'port', null, true);
    expect('tls' in doc.httpDatabases[0]).toBe(false);
    expect('port' in doc.httpDatabases[0]).toBe(false);
    expect(doc.httpDatabases[1]).toEqual({ id: 'F', engine: 'cassandra', host: 'c.example.com', keyspace: 'k', secret: '' });
    expect(configuredLocally(doc)).toEqual(['db:A']);
  });
});

describe('trace records from the database proxy', () => {
  it('show host:port and the SQL, not an https:// URL', () => {
    expect(traceTitleURL({ host: 'db.example.com', port: 5432, path: 'SELECT * FROM users WHERE id = $1', wire: 'postgres' }))
      .toBe('db.example.com:5432  SELECT * FROM users WHERE id = $1');
    expect(traceTitleURL({ host: 'api.example.com', port: 443, path: '/v1/x?y=1' })).toBe('https://api.example.com/v1/x?y=1');
    expect(traceTitleURL({ host: 'db', port: 3306, path: '/* app:report */ SELECT 1', wire: 'mysql' })).toBe('db:3306  /* app:report */ SELECT 1');
  });

  // Regression: the kind was guessed from the path, and an HTTP request to
  // a path starting with /* (GET /*) read as a database statement.
  it('take the kind from the record, not the path text', () => {
    expect(traceTitleURL({ host: 'api.example.com', port: 443, path: '/*' })).toBe('https://api.example.com/*');
    expect(traceTitleURL({ host: 'api.example.com', port: 443, path: '/*/items' })).toBe('https://api.example.com/*/items');
    expect(traceTitleURL({ host: 'db', port: 5432, path: '/ not a path', wire: 'postgres' })).toBe('db:5432  / not a path');
    // A statement stored before `wire` existed: the server reads it back as "sql".
    expect(traceTitleURL({ host: 'db', port: 5432, path: 'SELECT 1', wire: 'sql' })).toBe('db:5432  SELECT 1');
  });
});

describe('Security overview posture', () => {
  // It read `httpDatabases[].mode`, a key the profile never has: a workspace
  // whose only write policy was a database's (now every new Postgres/MySQL
  // entry's "Prompt before write") showed Guardrails as off.
  it('counts a database endpoint\'s write policy as Guardrails', () => {
    const row = { id: 'W', name: 'w' };
    expect(postureOf({ httpDatabases: [pg()] }, row).guardrails).toBe(true);
    expect(postureOf({ httpDatabases: [pg({ guardrail: 'off' })] }, row).guardrails).toBe(false);
  });
});
