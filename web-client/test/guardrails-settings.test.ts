import { describe, it, expect, vi } from 'vitest';

// posture.ts's hook pulls in the app store (it needs a browser `location`).
vi.mock('../src/app/store', () => ({ useRemote: () => null }));
import { modeSlot, bitbucketPolicyHost, gitLabPolicyHost } from '../src/features/editor/categories/CredentialsModel';
import { applyShipReclaim, applyShipSwitch } from '../src/features/editor/categories/shipSwitch';
import { postureOf } from '../src/features/security/posture';

describe('forge write-policy hosts (Guardrails)', () => {
  const slot = (host: string) => modeSlot({ gitHTTPSCredentials: [{ id: 'G', host }] }, { id: 'git:G', kind: 'git', arg: 'G' } as any);
  it('covers the subdomains the proxy enforces', () => {
    expect(slot('gitlab.com')).toEqual({ guardrail: 'gitlab' });
    expect(slot('foo.gitlab.com')).toEqual({ guardrail: 'gitlab' });
    expect(slot('gitlab.example.org')).toEqual({ guardrail: 'gitlab' });
    expect(slot('bitbucket.org')).toEqual({ guardrail: 'bitbucket' });
    expect(slot('x.bitbucket.org')).toEqual({ guardrail: 'bitbucket' });
    expect(slot('api.github.com')).toEqual({ guardrail: 'github' });
    expect(slot('git.example.com')).toBeNull();
    expect(gitLabPolicyHost('mygitlab.com')).toBe(false);
    expect(bitbucketPolicyHost('notbitbucket.org')).toBe(false);
  });
});

describe('Allow /ship and /steward', () => {
  it('off: states the legacy flag and drops a pending re-enable', () => {
    const d: any = { claudeShipReclaimToken: 'T' };
    applyShipSwitch(d, false);
    expect(d).toEqual({ claudeShipDisabled: true, claudeShipLegacyOff: false });
  });
  it('on in a workspace an earlier build switched off: the legacy flag stays until answered', () => {
    const d: any = { claudeShipDisabled: true };   // legacyOff absent = claudeShipDisabled
    applyShipSwitch(d, true);
    expect(d).toEqual({ claudeShipDisabled: false, claudeShipLegacyOff: true });
    applyShipReclaim(d, 'TOKEN');
    expect(d).toEqual({ claudeShipDisabled: false, claudeShipLegacyOff: false, claudeShipReclaimToken: 'TOKEN' });
  });
  it('"Turn Them Back On" does nothing once the switch is off again', () => {
    const d: any = { claudeShipDisabled: true, claudeShipLegacyOff: true };
    applyShipReclaim(d, 'TOKEN');
    expect(d).toEqual({ claudeShipDisabled: true, claudeShipLegacyOff: true });
  });
});


describe('Security Overview: Guardrails column', () => {
  const row = { id: 'W', name: 'W' };
  it('a database policy counts only for a usable endpoint', () => {
    const db = { id: 'D1', engine: 'postgres', host: 'db', guardrail: 'readOnly' };
    expect(postureOf({ httpDatabases: [db], configuredCredentialRefs: ['db:D1'] }, row).guardrails).toBe(true);
    expect(postureOf({ httpDatabases: [db], configuredCredentialRefs: [] }, row).guardrails).toBe(false);
    expect(postureOf({ httpDatabases: [db] }, row).guardrails).toBe(true);   // older host: no refs
  });
  it('a forge policy counts only with a usable credential for it', () => {
    const git = [{ id: 'G1', host: 'foo.gitlab.com' }];
    expect(postureOf({ guardrails: { gitlab: 'readOnly' }, gitHTTPSCredentials: git, configuredCredentialRefs: ['git:G1'] }, row).guardrails).toBe(true);
    expect(postureOf({ guardrails: { gitlab: 'readOnly' }, gitHTTPSCredentials: git, configuredCredentialRefs: [] }, row).guardrails).toBe(false);
    expect(postureOf({ guardrails: { aws: 'destructive' }, configuredCredentialRefs: [] }, row).guardrails).toBe(false);
    expect(postureOf({ guardrails: { aws: 'destructive' }, configuredCredentialRefs: ['aws'] }, row).guardrails).toBe(true);
  });
});
