// A paused session's composer sends its words and files with the resume
// (ChatView's resumeWithFiles). Kept apart from the view so its failure
// paths are testable without a DOM.

export interface ResumeAttachment { name: string; data: string; isImage: boolean }

export interface ResumeIO {
  /** POST …/resume; resolves to the answer, or null when none came. */
  request(body: { message: string; attachments?: ResumeAttachment[] }): Promise<any>;
  setText(f: (t: string) => string): void;
  setFiles(f: (x: File[]) => File[]): void;
  setNotice(n: string | null): void;
  setResuming(on: boolean): void;
  refreshSoon(): void;
}

export function fileB64(bytes: Uint8Array): string {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

export const UNREADABLE = "Not sent: a file couldn't be read (moved or deleted since it was added?). Remove it and send again.";
export const NOT_TAKEN = 'Not sent: the other machine didn\'t take it. Send again.';
export const FILES_NOT_TAKEN = "The message went, the files didn't: the other machine runs an older Bromure. Send them again or remove them.";

/** The words and files being sent leave the draft first: what's dropped or
 *  typed meanwhile stays the user's, and what's on its way has no Remove.
 *  A file that can't be read (removed since it was picked) puts them back
 *  -- ahead of anything added since -- with a notice; so does a resume that
 *  isn't taken. `resuming` goes off whatever happens. */
export async function resumeWithFiles(words: string, f: File[], io: ResumeIO): Promise<boolean> {
  const giveBack = () => { io.setText(t => t ? words + '\n\n' + t : words); io.setFiles(x => [...f, ...x]); };
  io.setNotice(null);
  io.setResuming(true);
  io.setText(() => '');
  io.setFiles(x => x.filter(y => !f.includes(y)));
  try {
    let attachments: ResumeAttachment[];
    try {
      attachments = await Promise.all(f.map(async x => ({
        name: x.name, data: fileB64(new Uint8Array(await x.arrayBuffer())), isImage: x.type.startsWith('image/'),
      })));
    } catch {
      giveBack();
      io.setNotice(UNREADABLE);
      return false;
    }
    let r: any = null;
    try { r = await io.request(f.length ? { message: words, attachments } : { message: words }); } catch { r = null; }
    io.refreshSoon();
    // (Words alone: older servers answer without an `ok`.)
    const taken = f.length ? r?.ok === true : r != null && !r.error;
    if (!taken || (typeof r.attachments === 'number' && r.attachments !== f.length)) {
      giveBack();
      io.setNotice(NOT_TAKEN);
      return false;
    }
    if (f.length && r.attachments == null) {
      io.setFiles(x => [...f, ...x]);
      io.setNotice(FILES_NOT_TAKEN);
    }
    return true;
  } finally {
    io.setResuming(false);
  }
}
