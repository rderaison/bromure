// What was pasted into the session keys panel, read as keys (session-keys.md,
// "Reading what was pasted"; PastedKeys in SessionKeys.swift, which this
// follows rule for rule). The text is only ever read here: never shown,
// logged or kept. What comes out holds the secrets just long enough to be sent
// (keysStore.ts); the caller drops it once it's gone.

import { parseEnv, slotFor } from '../editor/categories/envParse';

/** CredentialEditorType. */
export type KeyKind = 'agents' | 'git' | 'ssh' | 'aws' | 'digitalOcean' | 'linear' | 'twilio' | 'kubernetes' | 'docker' | 'database' | 'manual';

/** POST /profiles/{id}/keys {op:"add"}'s NewKey. */
export interface NewKey {
  kind: KeyKind;
  secret: string;
  host?: string; username?: string;          // git, docker
  id?: string; session?: string;             // aws (id, session), twilio (id = SID)
  name?: string; variable?: string; hosts?: string[];   // manual
}

/** A value that looks like a key, for a website the user names. */
export interface UnknownKey {
  secret: string;
  /** The variable it came with (a .env line); "" for a lone value. */
  variable: string;
}

export type Note = 'standIn' | 'agentKey' | 'privateKey' | 'awsSecretMissing' | 'twilioSecretMissing' | 'nothing';

export interface PasteReading {
  /** Recognised: added at once. */
  keys: NewKey[];
  /** Asked for one by one. */
  unknown: UnknownKey[];
  /** Why something wasn't added (the last one met). */
  note: Note | null;
}

export const NOTE_TEXT: Record<Note, string> = {
  standIn: 'That’s one of Bromure’s stand-ins, not the real key.',
  agentKey: 'An agent’s own key goes in Preferences, under Models.',
  privateKey: 'Import SSH keys in All Settings.',
  awsSecretMissing: 'AWS needs both: paste the access key and its secret together.',
  twilioSecretMissing: 'Twilio needs both: paste the SID and its secret together.',
  nothing: 'No key found in that.',
};

/** The most text read: a larger paste or file isn't keys. */
export const LONGEST = 1 << 20;

const manual = (name: string, variable: string, host: string) => ({ kind: 'manual' as const, name, variable, hosts: [host] });
/** The public start every key of a service has. */
const SHAPES: [string[], Omit<NewKey, 'secret'>][] = [
  [['ghp_', 'gho_', 'ghu_', 'ghs_', 'github_pat_'], { kind: 'git', host: 'github.com' }],
  [['glpat-'], { kind: 'git', host: 'gitlab.com' }],
  [['dop_v1_', 'doo_v1_'], { kind: 'digitalOcean' }],
  [['lin_api_'], { kind: 'linear' }],
  [['npm_'], manual('npm', 'NPM_TOKEN', 'registry.npmjs.org')],
  [['xoxb-'], manual('Slack', 'SLACK_BOT_TOKEN', 'slack.com')],
  [['xoxp-'], manual('Slack', 'SLACK_USER_TOKEN', 'slack.com')],
  [['xapp-'], manual('Slack', 'SLACK_APP_TOKEN', 'slack.com')],
  [['sk_live_', 'sk_test_', 'rk_live_', 'rk_test_'], manual('Stripe', 'STRIPE_API_KEY', 'stripe.com')],
  [['hf_'], manual('Hugging Face', 'HF_TOKEN', 'huggingface.co')],
  [['pypi-'], manual('PyPI', 'TWINE_PASSWORD', 'pypi.org')],
  [['SG.'], manual('SendGrid', 'SENDGRID_API_KEY', 'sendgrid.com')],
  [['gsk_'], manual('Groq', 'GROQ_API_KEY', 'groq.com')],
  [['sk-or-'], manual('OpenRouter', 'OPENROUTER_API_KEY', 'openrouter.ai')],
  [['AIza'], manual('Google', 'GOOGLE_API_KEY', 'googleapis.com')],
];

/** A key by its start: 16 characters at least, no blank in it. */
export function keyByShape(s: string): NewKey | null {
  if (s.length < 16 || /\s/.test(s)) return null;
  const hit = SHAPES.find(([starts]) => starts.some(p => s.startsWith(p)));
  return hit ? { ...hit[1], ...(hit[1].hosts ? { hosts: [...hit[1].hosts] } : {}), secret: s } : null;
}

const isStandIn = (s: string) => s.startsWith('brm_') || s.startsWith('bromure-');

function noted(s: string): Note | null {
  if (isStandIn(s)) return 'standIn';
  if (['sk-ant-', 'sk-proj-', 'sk-svcacct-', 'xai-'].some(p => s.startsWith(p))) return 'agentKey';
  if (s.length === 20 && (s.startsWith('AKIA') || s.startsWith('ASIA'))) return 'awsSecretMissing';
  return null;
}

/** A variable's name that says it holds a secret (not a PUBLIC or
 *  PUBLISHABLE one). */
export function saysSecret(name: string): boolean {
  const parts = new Set(name.toUpperCase().split('_'));
  if (parts.has('PUBLIC') || parts.has('PUBLISHABLE')) return false;
  return ['KEY', 'APIKEY', 'TOKEN', 'SECRET', 'PASSWORD', 'PASS', 'PWD', 'PAT', 'CREDENTIAL', 'CREDENTIALS'].some(p => parts.has(p));
}

function readOne(text: string, out: PasteReading) {
  let t = text;
  if (t.toLowerCase().startsWith('bearer ')) t = t.slice(7).trim();
  if (t.length > 1 && t[0] === t[t.length - 1] && '"\'`'.includes(t[0])) t = t.slice(1, -1);
  if (/\s/.test(t)) return;
  const n = noted(t);
  if (n) { out.note = n; return; }
  const k = keyByShape(t);
  if (k) { out.keys = [k]; return; }
  if (t.length >= 8) out.unknown = [{ secret: t, variable: '' }];
}

function put(out: PasteReading, k: NewKey) {
  // GH_TOKEN and GITHUB_TOKEN are one key.
  if (!out.keys.some(x => JSON.stringify(x) === JSON.stringify(k))) out.keys.push(k);
}

function readLines(vars: { name: string; value: string }[], out: PasteReading) {
  const aws: { id?: string; secret?: string; session?: string } = {};
  const twilio: { id?: string; secret?: string } = {};
  for (const { name, value } of vars) {
    if (isStandIn(value)) { out.note = 'standIn'; continue; }
    // A reference into 1Password is a value to look up, not a key of the
    // service's own shape.
    const s = value.startsWith('op://') ? null : slotFor(name);
    if (s) {
      switch (s.k) {
        case 'toolKey': out.note = 'agentKey'; break;
        case 'gitToken': put(out, { kind: 'git', host: s.host, secret: value }); break;
        case 'digitalOcean': put(out, { kind: 'digitalOcean', secret: value }); break;
        case 'linear': put(out, { kind: 'linear', secret: value }); break;
        case 'awsAccessKeyID': aws.id = value; break;
        case 'awsSecretAccessKey': aws.secret = value; break;
        case 'awsSessionToken': aws.session = value; break;
        case 'twilioSID': twilio.id = value; break;
        case 'twilioSecret': twilio.secret = value; break;
      }
      continue;
    }
    const n = noted(value);
    if (n) { out.note = n; continue; }
    const k = keyByShape(value);
    if (k) { put(out, k.kind === 'manual' ? { ...k, variable: name, name } : k); continue; }
    if (saysSecret(name) && value.length >= 8) out.unknown.push({ secret: value, variable: name });
  }
  if (aws.id && aws.secret) put(out, { kind: 'aws', id: aws.id, secret: aws.secret, ...(aws.session ? { session: aws.session } : {}) });
  else if (aws.id || aws.secret || aws.session) out.note = 'awsSecretMissing';
  if (twilio.id && twilio.secret) put(out, { kind: 'twilio', id: twilio.id, secret: twilio.secret });
  else if (twilio.id || twilio.secret) out.note = 'twilioSecretMissing';
}

/** Read pasted text: one value, NAME=value lines, or a kubeconfig. */
export function readPaste(text: string): PasteReading {
  const out: PasteReading = { keys: [], unknown: [], note: null };
  const t = text.trim();
  if (!t || new TextEncoder().encode(t).length > LONGEST) { out.note = 'nothing'; return out; }
  if (t.includes('-----BEGIN') && t.includes('PRIVATE KEY-----') && !t.includes('contexts:')) { out.note = 'privateKey'; return out; }
  if (t.includes('clusters:') && t.includes('contexts:')) { out.keys = [{ kind: 'kubernetes', secret: t }]; return out; }
  // A lone base64 value's "=" padding reads as a line with no value: dropped.
  const vars = parseEnv(t).filter(v => v.value !== '');
  if (vars.length && (t.includes('\n') || !keyByShape(t))) readLines(vars, out); else readOne(t, out);
  if (!out.keys.length && !out.unknown.length && !out.note) out.note = 'nothing';
  return out;
}

/** The kinds a running VM only reads at boot. */
export const BOOT_KINDS: KeyKind[] = ['ssh', 'aws', 'kubernetes'];
