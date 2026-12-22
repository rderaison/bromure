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

/** Read every file first: one that can't be read (removed since it was
 *  picked) leaves the draft -- words and files -- where it was, with a
 *  notice. The composer is cleared only once the request is ready, and
 *  `resuming` goes off whatever happens. */
export async function resumeWithFiles(words: string, f: File[], io: ResumeIO): Promise<boolean> {
  io.setNotice(null);
  io.setResuming(true);
  try {
    let attachments: ResumeAttachment[];
    try {
      attachments = await Promise.all(f.map(async x => ({
        name: x.name, data: fileB64(new Uint8Array(await x.arrayBuffer())), isImage: x.type.startsWith('image/'),
      })));
    } catch {
      io.setNotice(UNREADABLE);
      return false;
    }
    io.setText(() => ''); io.setFiles(() => []);
    let r: any = null;
    try { r = await io.request(f.length ? { message: words, attachments } : { message: words }); } catch { r = null; }
    io.refreshSoon();
    // (Words alone: older servers answer without an `ok`.)
    const taken = f.length ? r?.ok === true : r != null && !r.error;
    if (!taken || (typeof r.attachments === 'number' && r.attachments !== f.length)) {
      io.setText(t => t ? words + '\n\n' + t : words); io.setFiles(x => [...f, ...x]);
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
