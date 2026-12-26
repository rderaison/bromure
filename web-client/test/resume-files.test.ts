import { describe, it, expect } from 'vitest';
import { resumeWithFiles, UNREADABLE, NOT_TAKEN, type ResumeIO } from '../src/features/stage/chat/resumeFiles';

// Finding CWE-755, "An unreadable attachment clears the paused chat draft
// and disables sending": the composer was cleared and `resuming` set before
// the files were read; a file that couldn't be read (removed since it was
// picked) threw past the request's try/catch -- the words and files were
// gone and the composer stayed disabled.

function composer(text: string, files: File[], answer: () => Promise<any>) {
  const st = { text, files, notice: null as string | null, resuming: false, requests: 0 };
  const io: ResumeIO = {
    request: async () => { st.requests++; return answer(); },
    setText: f => { st.text = f(st.text); },
    setFiles: f => { st.files = f(st.files); },
    setNotice: n => { st.notice = n; },
    setResuming: on => { st.resuming = on; },
    refreshSoon: () => {},
  };
  return { st, io };
}

const file = (name = 'a.txt') => new File([new Uint8Array([104, 105])], name, { type: 'text/plain' });
/** A file whose bytes come when `release` is called (or fail with `fail`). */
// Files are read a slice at a time: the slice's bytes are what's slow or gone.
const slow = (name = 'slow.txt') => {
  const f = new File([new Uint8Array([104, 105])], name, { type: 'text/plain' });
  const realSlice = f.slice.bind(f);
  let release!: () => void, fail!: () => void;
  const gate = new Promise<void>((ok, no) => { release = ok; fail = () => no(new DOMException('gone', 'NotReadableError')); });
  Object.defineProperty(f, 'slice', { value: (a?: number, b?: number) => ({ arrayBuffer: async () => { await gate; return realSlice(a, b).arrayBuffer(); } }) });
  return { f, release: () => release(), fail: () => fail() };
};
const gone = (name = 'gone.png') => {
  const f = new File([new Uint8Array([1, 2])], name, { type: 'image/png' });
  Object.defineProperty(f, 'slice', { value: () => ({ arrayBuffer: () => Promise.reject(new DOMException('The requested file could not be read', 'NotReadableError')) }) });
  return f;
};

describe('a paused chat sends its files with the resume', () => {
  it('the finding: an unreadable file keeps the draft and the composer usable; nothing is sent', async () => {
    const f = [file(), gone()];
    const { st, io } = composer('please look', f, async () => ({ ok: true, attachments: 2 }));
    expect(await resumeWithFiles('please look', f, io)).toBe(false);
    expect(st.requests).toBe(0);
    expect(st.text).toBe('please look');
    expect(st.files).toEqual(f);
    expect(st.resuming).toBe(false);
    expect(st.notice).toBe(UNREADABLE);
  });

  it('a request that throws gives the draft back and turns resuming off', async () => {
    const f = [file()];
    const { st, io } = composer('hi', f, async () => { throw new Error('offline'); });
    expect(await resumeWithFiles('hi', f, io)).toBe(false);
    expect(st.text).toBe('hi');
    expect(st.files).toEqual(f);
    expect(st.resuming).toBe(false);
    expect(st.notice).toBe(NOT_TAKEN);
  });

  it('taken: the composer is cleared, the files went', async () => {
    const f = [file()];
    let during: { text: string; resuming: boolean } | null = null;
    const { st, io } = composer('hi', f, async () => { during = { text: st.text, resuming: st.resuming }; return { ok: true, attachments: 1 }; });
    expect(await resumeWithFiles('hi', f, io)).toBe(true);
    expect(during).toEqual({ text: '', resuming: true });
    expect(st.text).toBe('');
    expect(st.files).toEqual([]);
    expect(st.resuming).toBe(false);
    expect(st.notice).toBeNull();
  });

  it('words alone: given back when nobody took them, no files asked about', async () => {
    const lost = composer('carry on', [], async () => { throw new Error('offline'); });
    expect(await resumeWithFiles('carry on', [], lost.io)).toBe(false);
    expect(lost.st).toMatchObject({ text: 'carry on', notice: NOT_TAKEN });
    const no = composer('carry on', [], async () => ({ error: 'unknown session' }));
    expect(await resumeWithFiles('carry on', [], no.io)).toBe(false);
    expect(no.st.text).toBe('carry on');
    const yes = composer('carry on', [], async () => ({ ok: true }));
    expect(await resumeWithFiles('carry on', [], yes.io)).toBe(true);
    expect(yes.st).toMatchObject({ text: '', notice: null });
  });

  // Finding CWE-362, "Paused chat discards files dropped while resume
  // attachments are being read": the draft was reset after the read, wiping
  // a file dropped meanwhile; the file on its way still had a Remove.
  it('the finding: a file dropped while the others are read stays in the draft; what goes is out of it', async () => {
    const a = slow('a.txt');
    let sent: string[] = [];
    const { st, io } = composer('look', [a.f], async () => ({ ok: true, attachments: 1 }));
    const req = io.request;
    io.request = async body => { sent = body.attachments!.map(x => x.name); return req(body); };
    const going = resumeWithFiles('look', [a.f], io);
    // On its way: out of the draft (no Remove), and the composer is empty.
    expect(st.files).toEqual([]);
    expect(st.text).toBe('');
    const b = file('b.txt');
    st.files = [...st.files, b];
    a.release();
    expect(await going).toBe(true);
    expect(sent).toEqual(['a.txt']);
    expect(st.files).toEqual([b]);
    expect(st.resuming).toBe(false);
  });

  it('the finding: an unreadable file comes back ahead of one dropped meanwhile, with the words', async () => {
    const a = slow('a.txt');
    const { st, io } = composer('look', [a.f], async () => ({ ok: true, attachments: 1 }));
    const going = resumeWithFiles('look', [a.f], io);
    const b = file('b.txt');
    st.files = [...st.files, b];
    a.fail();
    expect(await going).toBe(false);
    expect(st.requests).toBe(0);
    expect(st.files).toEqual([a.f, b]);
    expect(st.text).toBe('look');
    expect(st.notice).toBe(UNREADABLE);
  });
});
