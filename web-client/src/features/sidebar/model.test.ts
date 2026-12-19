import { describe, expect, it } from 'vitest';
import type { AgentSession, RemoteState } from '../../core/remote/types';
import { buildListModel, shownBucket, bucket, statusLine, shipWatching, shipLabel, isQuiet, notesExcerpt } from './model';

const now = Date.parse('2026-12-18T12:00:00Z');
const ws = { id: 'w', name: 'Work', state: 'off' } as any;
const base = { id: 's', profileID: 'w', tool: 'claude', title: 'T', createdAt: '2026-12-18T10:00:00Z' } as AgentSession;

describe('memory saver: resting reads Ready', () => {
  it('a quiet session on an off machine shows idle, the engine still sees asleep', () => {
    const s = { ...base, restingIdle: true } as AgentSession;
    const m = buildListModel({ workspaces: [ws], agentSessions: [s] } as RemoteState, now);
    expect(isQuiet(s)).toBe(true);
    expect(bucket(s, m)).toBe('asleep');
    expect(shownBucket(s, m)).toBe('idle');
    expect(statusLine(s, m)).toBe('Ready');
    const plain = buildListModel({ workspaces: [ws], agentSessions: [base] } as RemoteState, now);
    expect(shownBucket(base, plain)).toBe('asleep');
  });
  it('waking a quiet session reads Working…', () => {
    const s = { ...base, restingIdle: true, launchingSince: '2026-12-18T11:59:00Z' } as AgentSession;
    const m = buildListModel({ workspaces: [ws], agentSessions: [s] } as RemoteState, now);
    expect(statusLine(s, m)).toBe('Working…');
    expect(statusLine({ ...s, restingIdle: false }, m)).toBe('Waking up…');
  });
});

describe('/ship watch', () => {
  it('counts for 75 minutes after the last report, only with a tab', () => {
    const s = { ...base, windowIndex: 1, shipWatch: '#41', shipWatchSeen: new Date(now - 60 * 60_000).toISOString() } as AgentSession;
    expect(shipWatching(s, now)).toBe('#41');
    expect(shipWatching({ ...s, shipWatchSeen: new Date(now - 76 * 60_000).toISOString() }, now)).toBeNull();
    expect(shipWatching({ ...s, windowIndex: undefined }, now)).toBeNull();
    expect(shipLabel('#41')).toBe('PR #41');
    expect(shipLabel('feature/x')).toBe('feature/x');
  });
});

describe('notes tooltip', () => {
  it('first five lines, at most 300 characters, an ellipsis when cut', () => {
    expect(notesExcerpt('  ')).toBe('');
    expect(notesExcerpt('a\nb')).toBe('a\nb');
    expect(notesExcerpt('1\n2\n3\n4\n5\n6')).toBe('1\n2\n3\n4\n5…');
    expect(notesExcerpt('x'.repeat(400))).toBe('x'.repeat(300) + '…');
  });
});
