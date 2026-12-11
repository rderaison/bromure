import { describe, it, expect } from 'vitest';
import { pastedFiles, isRealText } from '../src/features/stage/chat/pasteFiles';

// Cmd/Ctrl-V into a chat composer attaches a clipboard image the way a drop
// does, unless real text came with it (the Mac composers' rules).

const png = (name = 'image.png') => new File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], name, { type: 'image/png' });
const clip = (files: File[], text = '') => ({ files, getData: (t: string) => (t === 'text/plain' ? text : '') });

describe('pasting into a chat composer', () => {
  it('attaches a lone clipboard image, named like the Mac does', () => {
    const f = pastedFiles(clip([png()]));
    expect(f?.map(x => x.name)).toEqual(['pasted-image.png']);
    expect(f?.[0].type).toBe('image/png');
    expect(f?.[0].size).toBe(4);
  });

  it('names a JPEG pasted-image.jpg', () => {
    const jpg = new File([new Uint8Array([0xff, 0xd8])], 'image.jpeg', { type: 'image/jpeg' });
    expect(pastedFiles(clip([jpg]))?.[0].name).toBe('pasted-image.jpg');
  });

  it("attaches a browser's Copy Image (its text is a lone URL or blank)", () => {
    expect(pastedFiles(clip([png()], 'https://example.com/cat.png'))).toHaveLength(1);
    expect(pastedFiles(clip([png()], 'data:image/png;base64,AAAA'))).toHaveLength(1);
    expect(pastedFiles(clip([png()], '  \n '))).toHaveLength(1);
  });

  it('pastes spreadsheet cells as text, not as their picture', () => {
    expect(pastedFiles(clip([png()], 'Q1\t120\nQ2\t140'))).toBeNull();
    expect(pastedFiles(clip([png()], 'see https://example.com'))).toBeNull();
  });

  it("attaches copied files whose text is only their names, paths or file URLs, keeping their names", () => {
    const shot = png('Screenshot 1.png'), pdf = new File(['%PDF'], 'spec.pdf', { type: 'application/pdf' });
    expect(pastedFiles(clip([shot, pdf], 'Screenshot 1.png\nspec.pdf'))?.map(f => f.name)).toEqual(['Screenshot 1.png', 'spec.pdf']);
    expect(pastedFiles(clip([pdf], '/home/me/docs/spec.pdf'))).toHaveLength(1);
    expect(pastedFiles(clip([shot, pdf], 'file:///a/Screenshot%201.png\nfile:///a/spec.pdf'))).toHaveLength(2);
    expect(pastedFiles(clip([pdf], 'copy\nfile:///a/spec.pdf'))).toHaveLength(1);
  });

  it('leaves a plain text paste alone', () => {
    expect(pastedFiles(clip([], 'hello'))).toBeNull();
    expect(isRealText('hello', [])).toBe(true);
  });
});
