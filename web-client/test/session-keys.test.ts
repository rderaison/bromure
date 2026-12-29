import { afterEach, describe, expect, it, vi } from 'vitest';
import { readPaste, saysSecret, type PasteReading } from '../src/features/keys/pasteReader';
import { KeysStore } from '../src/features/keys/keysStore';
import { nameList, pillKinds } from '../src/features/keys/KeysPanel';

// The session keys panel (session-keys.md; PastedKeys in SessionKeys.swift,
// whose rules these follow, SessionKeysTests.swift's cases among them): what
// a paste is read as, and the server's answers. A pasted secret is only ever
// sent: never shown, logged or kept.

const GH = 'ghp_' + 'a'.repeat(36);
const kinds = (p: PasteReading) => p.keys.map(k => k.kind);

describe('reading one pasted value', () => {
  it.each([
    [GH, 'git', 'github.com', GH],
    ['  "glpat-abcdefghijklmnopqrst"\n', 'git', 'gitlab.com', 'glpat-abcdefghijklmnopqrst'],
    ['Bearer dop_v1_' + '0'.repeat(64), 'digitalOcean', undefined, 'dop_v1_' + '0'.repeat(64)],
    ['lin_api_' + 'x'.repeat(40), 'linear', undefined, 'lin_api_' + 'x'.repeat(40)],
    ['npm_' + 'x'.repeat(36), 'manual', undefined, 'npm_' + 'x'.repeat(36)],
    ["'github_pat_11ABCDEFG0123456789_abcdefghijklmnop'", 'git', 'github.com', 'github_pat_11ABCDEFG0123456789_abcdefghijklmnop'],
  ])('%s → known by how it starts', (text, kind, host, secret) => {
    const p = readPaste(text);
    expect(kinds(p)).toEqual([kind]); expect(p.unknown).toEqual([]); expect(p.note).toBeNull();
    expect(p.keys[0].host).toBe(host);
    expect(p.keys[0].secret).toBe(secret);
  });

  it.each([
    ['npm_abcdefghijklmnop', 'npm', 'NPM_TOKEN', 'registry.npmjs.org'],
    ['xoxb-1234-5678-abcdefgh', 'Slack', 'SLACK_BOT_TOKEN', 'slack.com'],
    ['xoxp-1234-5678-abcdefgh', 'Slack', 'SLACK_USER_TOKEN', 'slack.com'],
    ['xapp-1-A0123-abcdefgh', 'Slack', 'SLACK_APP_TOKEN', 'slack.com'],
    ['sk_' + 'live_abcdefghijklmnop', 'Stripe', 'STRIPE_API_KEY', 'stripe.com'],
    ['rk_test_abcdefghijklmnop', 'Stripe', 'STRIPE_API_KEY', 'stripe.com'],
    ['hf_abcdefghijklmnopqr', 'Hugging Face', 'HF_TOKEN', 'huggingface.co'],
    ['pypi-AgEIcHlwaS5vcmcCJ', 'PyPI', 'TWINE_PASSWORD', 'pypi.org'],
    ['SG.abcdefgh.ijklmnopq', 'SendGrid', 'SENDGRID_API_KEY', 'sendgrid.com'],
    ['gsk_abcdefghijklmnop', 'Groq', 'GROQ_API_KEY', 'groq.com'],
    ['sk-or-v1-abcdefghijkl', 'OpenRouter', 'OPENROUTER_API_KEY', 'openrouter.ai'],
    ['AIzaSyAbcdefghijklmn', 'Google', 'GOOGLE_API_KEY', 'googleapis.com'],
  ])('%s → %s, %s for %s', (v, name, variable, host) => {
    expect(readPaste(v).keys).toEqual([{ kind: 'manual', secret: v, name, variable, hosts: [host] }]);
  });

  it('a known start on fewer than 16 characters is no key of that service', () => {
    expect(readPaste('hf_abcdefghijk').keys).toEqual([]);
    expect(readPaste('hf_abcdefghijk').unknown).toEqual([{ secret: 'hf_abcdefghijk', variable: '' }]);
  });

  it.each([
    ['brm_abcdefabcdefabcdef', 'standIn'], ['bromure-abcdefgh', 'standIn'],
    ['sk-ant-api03-abcdefabcdefabcdef', 'agentKey'], ['sk-proj-abcdef', 'agentKey'], ['sk-svcacct-abcdef', 'agentKey'], ['xai-abcdefgh', 'agentKey'],
    ['AKIAIOSFODNN7EXAMPLE', 'awsSecretMissing'], ['ASIAIOSFODNN7EXAMPLE', 'awsSecretMissing'],
    ['-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----', 'privateKey'],
    ['-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----', 'privateKey'],
  ])('%s → a note, nothing added', (v, note) => {
    const r = readPaste(v);
    expect(r.keys).toEqual([]); expect(r.unknown).toEqual([]);
    expect(r.note).toBe(note);
  });

  it('nothing in it; a lone value of 8+ is asked about, padding and all', () => {
    for (const t of ['', '   ', 'hello there, how are you', 'short']) expect(readPaste(t).note).toBe('nothing');
    const u = readPaste('c2VjcmV0LXZhbHVl=');
    expect(u.unknown).toEqual([{ secret: 'c2VjcmV0LXZhbHVl=', variable: '' }]); expect(u.keys).toEqual([]);
    expect(readPaste('  zq81Vn0aPx7Lw2  ').unknown).toEqual([{ secret: 'zq81Vn0aPx7Lw2', variable: '' }]);
  });

  it('more than a megabyte is no key', () => {
    expect(readPaste('x'.repeat((1 << 20) + 1)).note).toBe('nothing');
  });
});

describe('reading a .env', () => {
  it('known ones, one to ask about, and what isn’t a key left out', () => {
    const p = readPaste([
      '# app', 'PORT=3000', 'NODE_ENV=production',
      `export GH_TOKEN='${GH}'`, `GITHUB_TOKEN=${GH}`,
      'AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE', 'AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY',
      'PAYMENTS_KEY=sk_' + 'live_abcdefghijklmnopqrstuvwx', 'ACME_API_TOKEN=0123456789abcdef',
      'STRIPE_PUBLISHABLE_KEY=pk_live_abcdefghijkl', 'ANTHROPIC_API_KEY=sk-ant-api03-abcdef',
      'VAULTED_TOKEN=op://vault/item/field',
    ].join('\n'));
    expect(kinds(p)).toEqual(['git', 'manual', 'aws']);
    expect(p.keys[1].variable).toBe('PAYMENTS_KEY'); expect(p.keys[1].name).toBe('PAYMENTS_KEY'); expect(p.keys[1].hosts).toEqual(['stripe.com']);
    expect(p.unknown.map(u => u.variable)).toEqual(['ACME_API_TOKEN', 'VAULTED_TOKEN']);
    expect(p.note).toBe('agentKey');
  });

  it("the services' own names, AWS and Twilio put together", () => {
    const r = readPaste([
      'AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE', 'AWS_SECRET_ACCESS_KEY=abcdEFGH1234', 'AWS_SESSION_TOKEN=FwoGZXIvYXdzEJr',
      'TWILIO_ACCOUNT_SID=AC123', 'TWILIO_AUTH_TOKEN=tok123456', 'LINEAR_API_KEY=lin_api_abc', 'DIGITALOCEAN_TOKEN=dop_v1_abc',
    ].join('\n'));
    expect(r.keys).toEqual([
      { kind: 'linear', secret: 'lin_api_abc' },
      { kind: 'digitalOcean', secret: 'dop_v1_abc' },
      { kind: 'aws', id: 'AKIAIOSFODNN7EXAMPLE', secret: 'abcdEFGH1234', session: 'FwoGZXIvYXdzEJr' },
      { kind: 'twilio', id: 'AC123', secret: 'tok123456' },
    ]);
    expect(r.note).toBeNull();
  });

  it('~/.aws/credentials; half of AWS says what is missing', () => {
    expect(kinds(readPaste('aws_access_key_id = AKIAIOSFODNN7EXAMPLE\naws_secret_access_key = abcdefabcdef'))).toEqual(['aws']);
    expect(readPaste('AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE').note).toBe('awsSecretMissing');
    expect(readPaste('AWS_SECRET_ACCESS_KEY=abcdEFGH1234').note).toBe('awsSecretMissing');
    expect(readPaste('TWILIO_AUTH_TOKEN=abc12345').note).toBe('twilioSecretMissing');
    expect(readPaste('TWILIO_ACCOUNT_SID=AC0123456789').note).toBe('twilioSecretMissing');
  });

  it('a stand-in on a line; the same key twice is one; no key at all', () => {
    expect(readPaste('GITHUB_TOKEN=brm_abcdefabcdef').note).toBe('standIn');
    expect(readPaste('GITHUB_TOKEN=brm_abcdefabcdef').keys).toEqual([]);
    expect(readPaste(`A=${GH}\nB=${GH}`).keys).toHaveLength(1);
    expect(readPaste('PORT=8080\nDEBUG=1').note).toBe('nothing');
    expect(readPaste('SHORT_TOKEN=abc').note).toBe('nothing');
    // A 1Password reference is no GitHub token, whatever its name.
    expect(readPaste('GITHUB_TOKEN=op://vault/item/field')).toEqual({ keys: [], unknown: [{ secret: 'op://vault/item/field', variable: 'GITHUB_TOKEN' }], note: null });
  });

  it('which names say they hold a secret', () => {
    for (const n of ['API_KEY', 'MY_TOKEN', 'DB_PASSWORD', 'GH_PAT', 'X_APIKEY', 'SVC_CREDENTIALS', 'a_secret']) expect(saysSecret(n)).toBe(true);
    for (const n of ['PUBLIC_KEY', 'STRIPE_PUBLISHABLE_KEY', 'KEYBOARD', 'TOKENS', 'PORT']) expect(saysSecret(n)).toBe(false);
  });
});

describe('a kubeconfig', () => {
  it('"clusters:" and "contexts:" → the whole text, for the server to read', () => {
    const k = 'apiVersion: v1\nclusters: []\ncontexts: []';
    expect(readPaste(k).keys).toEqual([{ kind: 'kubernetes', secret: k }]);
    expect(readPaste('clusters:\n- cluster: {server: https://x}\n').keys.some(x => x.kind === 'kubernetes')).toBe(false);
  });
  it('one with a private key in it is still a kubeconfig', () => {
    const k = 'clusters: []\nusers: [{user: {client-key-data: "-----BEGIN RSA PRIVATE KEY-----"}}]\ncontexts: []';
    expect(kinds(readPaste(k))).toEqual(['kubernetes']);
  });
});

describe('names in a notice', () => {
  it('as Foundation lists them', () => {
    expect(nameList(['GitHub'])).toBe('GitHub');
    expect(nameList(['GitHub', 'AWS'])).toBe('GitHub and AWS');
    expect(nameList(['GitHub', 'AWS', 'Linear'])).toBe('GitHub, AWS, and Linear');
  });
});

describe('the pill', () => {
  it('up to three kinds, each once', () => {
    const k = (kind: string) => ({ ref: kind + Math.random(), kind, title: kind, hosts: [], asks: false, removable: true }) as any;
    expect(pillKinds([k('git'), k('git'), k('aws'), k('manual'), k('linear')])).toEqual(['git', 'aws', 'manual']);
    expect(pillKinds([])).toEqual([]);
  });
});

// ── the server's answers ──────────────────────────────────────────────────

const answer = (o: any = {}) => ({ ok: true, name: 'web-app', running: true, restart: false, keys: [], offers: [], ...o });
function fakeHost(reply: (method: string, path: string, body: any) => { status: number; json: any } | Error) {
  const calls: { method: string; path: string; body: any }[] = [];
  const host: any = {
    request: async (method: string, path: string, body: any, opts: any) => {
      calls.push({ method, path, body });
      const r = reply(method, path, body);
      if (r instanceof Error) throw r;
      if (opts?.statusInto) opts.statusInto.status = r.status;
      return r.json;
    },
  };
  return { host, calls };
}

afterEach(() => vi.restoreAllMocks());

describe('KeysStore', () => {
  it('404 on GET: absent (no pill)', async () => {
    const { host } = fakeHost(() => ({ status: 404, json: { error: 'not simulated' } }));
    const s = new KeysStore(host, 'W');
    await s.load();
    expect(s.snapshot()).toEqual({ k: 'absent' });
  });

  it('loads once unless asked again; the path is the workspace\'s', async () => {
    const { host, calls } = fakeHost(() => ({ status: 200, json: answer({ keys: [{ ref: 'git:1', kind: 'git', title: 'GitHub', hosts: ['github.com'], asks: false, removable: true }] }) }));
    const s = new KeysStore(host, 'A B');
    await s.load(); await s.load();
    expect(calls.map(c => `${c.method} ${c.path}`)).toEqual(['GET /profiles/A%20B/keys']);
    await s.load(true);
    expect(calls).toHaveLength(2);
    const st = s.snapshot();
    expect(st.k === 'ok' && st.data.keys[0].title).toBe('GitHub');
  });

  it('at most 6 offers', async () => {
    const offers = Array.from({ length: 9 }, (_, i) => ({ from: 'X', workspace: 'w', ref: `r${i}`, kind: 'linear', title: 'L' }));
    const { host } = fakeHost(() => ({ status: 200, json: answer({ offers }) }));
    const s = new KeysStore(host, 'W');
    await s.load();
    const st = s.snapshot();
    expect(st.k === 'ok' && st.data.offers.length).toBe(6);
  });

  it('add: the body is the contract\'s; "added" comes back for Undo, which removes each', async () => {
    const { host, calls } = fakeHost((m, _p, b) => m === 'POST' && b.op === 'add' ? { status: 200, json: answer({ added: ['git:9'] }) } : { status: 200, json: answer() });
    const s = new KeysStore(host, 'W');
    const r = await s.add([{ kind: 'git', secret: GH, host: 'github.com', username: '' }]);
    expect(r).toMatchObject({ k: 'ok', added: ['git:9'] });
    expect(calls[0].body).toEqual({ op: 'add', keys: [{ kind: 'git', secret: GH, host: 'github.com', username: '' }], replace: false });
    await s.undo(['git:9', 'manual:2']);
    expect(calls.slice(1).map(c => c.body)).toEqual([{ op: 'remove', ref: 'git:9' }, { op: 'remove', ref: 'manual:2' }]);
  });

  it('409: exists, nothing saved; Replace sends the same with replace:true', async () => {
    const { host, calls } = fakeHost((_m, _p, b) => b.replace ? { status: 200, json: answer({ added: [] }) } : { status: 409, json: { ok: false, exists: ['GitHub'], error: 'there' } });
    const s = new KeysStore(host, 'W');
    const keys = [{ kind: 'git' as const, secret: GH, host: 'github.com' }];
    expect(await s.add(keys)).toEqual({ k: 'exists', titles: ['GitHub'] });
    expect(await s.add(keys, true)).toMatchObject({ k: 'ok' });
    expect(calls[1].body.replace).toBe(true);
  });

  it('400: the server\'s words; the link: a fixed text that holds no secret, never logged, and a read again', async () => {
    const log = [vi.spyOn(console, 'log'), vi.spyOn(console, 'warn'), vi.spyOn(console, 'error'), vi.spyOn(console, 'debug'), vi.spyOn(console, 'info')];
    let n = 0;
    const { host, calls } = fakeHost(m => {
      if (m === 'GET') return { status: 200, json: answer() };
      return n++ === 0 ? { status: 400, json: { ok: false, error: 'A Git token needs its host.' } } : new Error(`connection lost while sending ${GH}`);
    });
    const s = new KeysStore(host, 'W');
    expect(await s.add([{ kind: 'git', secret: GH }])).toEqual({ k: 'error', message: 'A Git token needs its host.' });
    const lost = await s.add([{ kind: 'git', secret: GH, host: 'github.com' }]);
    expect(lost.k).toBe('error');
    expect(JSON.stringify(lost)).not.toContain(GH);
    await new Promise(r => setTimeout(r, 0));
    expect(calls.at(-1)?.method).toBe('GET');
    for (const l of log) for (const c of l.mock.calls) expect(JSON.stringify(c)).not.toContain(GH);
    expect(JSON.stringify(s.snapshot())).not.toContain(GH);
  });

  it('copy and remove: their bodies', async () => {
    const { host, calls } = fakeHost(() => ({ status: 200, json: answer({ added: ['linear:1'] }) }));
    const s = new KeysStore(host, 'W');
    await s.copy({ from: 'U-1', workspace: 'website', ref: 'linear', kind: 'linear', title: 'Linear' });
    await s.remove('git:1');
    expect(calls.map(c => c.body)).toEqual([{ op: 'copy', from: 'U-1', ref: 'linear' }, { op: 'remove', ref: 'git:1' }]);
  });
});

describe('"Later" on the restart banner', () => {
  it("is the workspace's own, and holds until the restart is done", async () => {
    let restart = true;
    const mk = () => { const { host } = fakeHost(() => ({ status: 200, json: answer({ restart }) })); return host; };
    const a = new KeysStore(mk(), 'A'), b = new KeysStore(mk(), 'B');
    await a.load(); await b.load();
    a.putOff();
    expect(a.snapshot()).toMatchObject({ k: 'ok', later: true });
    expect(b.snapshot()).toMatchObject({ k: 'ok', later: false });   // another workspace still asks
    await a.load(true);
    expect(a.snapshot()).toMatchObject({ later: true });             // a reread keeps it while due
    restart = false; await a.load(true);
    expect(a.snapshot()).toMatchObject({ later: false });
    restart = true; await a.load(true);
    expect(a.snapshot()).toMatchObject({ later: false });            // a new restart asks again
  });
});
