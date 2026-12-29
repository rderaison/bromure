// EnvFileImport.swift's reading of an env file: which names hold which
// credential (slotFor), and the literal NAME=value lines (parseEnv). Shared by
// Import env file… (CredentialsEnvImport.tsx) and the session keys panel.

import type { Tool } from '../model';

export type Slot =
  | { k: 'toolKey'; tool: Tool } | { k: 'gitToken'; host: string } | { k: 'digitalOcean' } | { k: 'linear' }
  | { k: 'awsAccessKeyID' } | { k: 'awsSecretAccessKey' } | { k: 'awsSessionToken' } | { k: 'twilioSID' } | { k: 'twilioSecret' };

export function slotFor(name: string): Slot | null {
  switch (name.toUpperCase()) {
    case 'ANTHROPIC_API_KEY': return { k: 'toolKey', tool: 'claude' };
    case 'OPENAI_API_KEY': return { k: 'toolKey', tool: 'codex' };
    case 'XAI_API_KEY': return { k: 'toolKey', tool: 'grok' };
    case 'MOONSHOT_API_KEY': case 'KIMI_API_KEY': return { k: 'toolKey', tool: 'kimi' };
    case 'META_API_KEY': return { k: 'toolKey', tool: 'muse' };
    case 'GH_TOKEN': case 'GITHUB_TOKEN': return { k: 'gitToken', host: 'github.com' };
    case 'GITLAB_TOKEN': case 'GLAB_TOKEN': return { k: 'gitToken', host: 'gitlab.com' };
    case 'DIGITALOCEAN_ACCESS_TOKEN': case 'DIGITALOCEAN_TOKEN': case 'DO_TOKEN': return { k: 'digitalOcean' };
    case 'LINEAR_API_KEY': return { k: 'linear' };
    case 'AWS_ACCESS_KEY_ID': return { k: 'awsAccessKeyID' };
    case 'AWS_SECRET_ACCESS_KEY': return { k: 'awsSecretAccessKey' };
    case 'AWS_SESSION_TOKEN': return { k: 'awsSessionToken' };
    case 'TWILIO_ACCOUNT_SID': case 'TWILIO_API_KEY_SID': case 'TWILIO_API_KEY': return { k: 'twilioSID' };
    case 'TWILIO_AUTH_TOKEN': case 'TWILIO_API_SECRET': case 'TWILIO_API_KEY_SECRET': return { k: 'twilioSecret' };
    default: return null;
  }
}

const VALID_NAME = /^[\p{L}_][\p{L}\p{N}_]*$/u;

/** EnvFileImport.literalValue: nil when only a shell could resolve it. */
function literalValue(raw: string): string | null {
  const v = raw.trim();
  if (!v) return '';
  const q = v[0];
  if (q === "'" || q === '"') {
    const close = v.indexOf(q, 1);
    if (close < 0) return null;
    const inner = v.slice(1, close);
    if (q === '"') {
      if (inner.includes('$') || inner.includes('`')) return null;
      return inner.replace(/\\"/g, '"').replace(/\\\\/g, '\\');
    }
    return inner;
  }
  let bare = v;
  const hash = bare.indexOf(' #');
  if (hash >= 0) bare = bare.slice(0, hash).trim();
  if (bare.includes('$') || bare.includes('`')) return null;
  return bare;
}

/** EnvFileImport.parse — literal assignments only; later ones win. */
export function parseEnv(text: string): { name: string; value: string }[] {
  const by = new Map<string, string>();
  for (const raw of text.split('\n')) {
    let line = raw.trim();
    if (!line || line.startsWith('#')) continue;
    for (const p of ['export ', 'declare -x ']) if (line.startsWith(p)) line = line.slice(p.length).trim();
    const eq = line.indexOf('=');
    if (eq < 0) continue;
    const name = line.slice(0, eq).trim();
    if (!VALID_NAME.test(name)) continue;
    const value = literalValue(line.slice(eq + 1));
    if (value == null) continue;
    by.set(name, value);
  }
  return [...by].map(([name, value]) => ({ name, value }));
}
