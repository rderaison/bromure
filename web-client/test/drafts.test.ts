import { describe, it, expect } from 'vitest';
import { setDraft, getDraft } from '../src/features/stage/chat/drafts';

// The composer's draft was its component's state: gone when the chat
// remounted (the session fell asleep, another one was looked at).
describe('a composer draft', () => {
  it('is kept by session, outside the composer', () => {
    setDraft('h:s1', 'text', 'half a thou');
    setDraft('h:s1', 'text', t => t + 'ght');
    setDraft('h:s1', 'files', [new File(['a'], 'a.txt')]);
    expect(getDraft('h:s1').text).toBe('half a thought');
    expect(getDraft('h:s1').files.map(f => f.name)).toEqual(['a.txt']);
    expect(getDraft('h:s2').text).toBe('');
  });
  it('is forgotten once sent', () => {
    setDraft('h:s3', 'text', 'x'); setDraft('h:s3', 'text', '');
    expect(getDraft('h:s3')).toBe(getDraft('h:never'));
  });
});
