import { describe, expect, it } from 'vitest';
import { agentStatus, parseUpdate, rowFailed, rowStatus, unsettled, type UpdateRow } from './agentUpdate';

const row = (o: Partial<UpdateRow>): UpdateRow => ({ id: '1', name: 'm', phase: 'finished', agents: [], restarted: 0, pending: 0, ...o });

describe('agent update', () => {
  it('takes only a real answer', () => {
    expect(parseUpdate({ error: 'x' })).toBeNull();
    expect(parseUpdate(null)).toBeNull();
    expect(parseUpdate({ running: true, rows: [{ id: '1' }, {}] })?.rows).toHaveLength(1);
  });
  it('says what is left to restart before what was', () => {
    expect(rowStatus(row({ pending: 2, manual: 1, restarted: 1 }))).toBe('Restarts when idle: 2');
    expect(rowStatus(row({ manual: 1, restarted: 1 }))).toBe('Restart yourself: 1');
    expect(rowStatus(row({ restarted: 1 }))).toBe('Restarted: 1');
    expect(rowStatus(row({}))).toBe('Updated');
    expect(rowStatus(row({ phase: 'failed', why: 'Not connected' }))).toBe('Not connected');
  });
  it('is followed until every restart is done', () => {
    expect(unsettled({ running: false, cancelled: false, rows: [row({ pending: 1 })] })).toBe(true);
    expect(unsettled({ running: false, cancelled: false, rows: [row({ manual: 1 })] })).toBe(false);
  });
  it('counts one failed agent as a failed row', () => {
    expect(rowFailed(row({ agents: [{ tool: 'codex', phase: 'failed', why: 'no network' }] }))).toBe(true);
    expect(agentStatus({ tool: 'claude', phase: 'done', before: '1', after: '2' })).toBe('1 → 2');
    expect(agentStatus({ tool: 'claude', phase: 'done', before: '2', after: '2' })).toBe('2');
  });
});
