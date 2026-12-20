import { describe, expect, it } from 'vitest';
import { markdownBlocks } from '../src/features/inbox/MarkdownBlocks';

// The inbox letter's block split, as CodingKanbanView.swift's MarkdownBlocks does it.
describe('inbox markdown blocks', () => {
  it('splits headings, bullets, code and paragraphs like the Mac', () => {
    const b = markdownBlocks('Intro line\nsame paragraph\n\n## Retry window\n- one\n* two\n```\nlet x = 1\n```\nTail');
    expect(b).toEqual([
      { t: 'paragraph', text: 'Intro line same paragraph' },
      { t: 'heading', level: 2, text: 'Retry window' },
      { t: 'bullet', items: ['one', 'two'] },
      { t: 'code', lines: ['let x = 1'] },
      { t: 'paragraph', text: 'Tail' },
    ]);
  });
  it('caps headings at level 3 and keeps an unclosed fence', () => {
    expect(markdownBlocks('##### Deep')).toEqual([{ t: 'heading', level: 3, text: 'Deep' }]);
    expect(markdownBlocks('```\nopen')).toEqual([{ t: 'code', lines: ['open'] }]);
  });
});
