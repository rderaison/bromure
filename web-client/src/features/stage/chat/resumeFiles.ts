// A paused session's composer sends its words and files with the resume
// (ChatView's resumeWithFiles). Kept apart from the view so its failure
// paths are testable without a DOM.

import { fitsInRequest, inlineAttachments, withPaths, TOO_BIG_WHILE_OFF, type InlineAttachment, type StageResult } from './stageFiles';

export type ResumeAttachment = InlineAttachment;

export interface ResumeIO {
  /** POST …/resume; resolves to the answer, or null when none came. */
  request(body: { message: string; attachments?: ResumeAttachment[] }): Promise<any>;
  setText(f: (t: string) => string): void;
  setFiles(f: (x: File[]) => File[]): void;
  setNotice(n: string | null): void;
  setResuming(on: boolean): void;
  refreshSoon(): void;
  /** Files too large for the request are copied into the workspace first
   *  (stageFiles.ts): only while it runs. Absent: they always ride inline. */
  workspaceRunning?(): boolean;
  stage?(files: File[]): Promise<StageResult>;
  /** Removes copied files again: a resume the server refused won't use them. */
  unstage?(paths: string[]): void;
}

export const UNREADABLE = "Not sent: a file couldn't be read (moved or deleted since it was added?). Remove it and send again.";
const notCopied = (names: string[], reason?: string) =>
  `Not sent: ${names.map(n => `“${n}”`).join(', ')} couldn't be copied to the workspace. ${reason ? reason.replace(/\.?$/, '. ') : ''}Send again, or remove ${names.length > 1 ? 'them' : 'it'}.`;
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
    let attachments: ResumeAttachment[] = [];
    let message = words;
    let stagedPaths: string[] = [];
    // Too large for one request (any file over 8 MB, or all together over
    // 16 MB): copied in first, their paths in the message.
    const staged = f.length > 0 && !!io.stage && !fitsInRequest({ message: words }, f);
    if (staged) {
      if (!io.workspaceRunning?.()) {
        giveBack();
        io.setNotice(TOO_BIG_WHILE_OFF);
        return false;
      }
      const r = await io.stage!(f);
      if (r.stopped || r.failed.length) {
        giveBack();
        io.setNotice(r.stopped ? null : notCopied(r.failed, r.reason));
        return false;
      }
      message = withPaths(words, r.paths);
      stagedPaths = r.paths;
    } else {
      try {
        attachments = await inlineAttachments(f);
      } catch {
        giveBack();
        io.setNotice(UNREADABLE);
        return false;
      }
    }
    const inline = attachments.length > 0;
    let r: any = null;
    try { r = await io.request(inline ? { message, attachments } : { message }); } catch { r = null; }
    io.refreshSoon();
    // (Words alone: older servers answer without an `ok`.)
    const taken = inline ? r?.ok === true : r != null && !r.error;
    if (!taken || (inline && typeof r.attachments === 'number' && r.attachments !== f.length)) {
      // Refused (an answer that says so): the copies go. A lost answer may
      // have resumed with them: they stay.
      if (r != null && stagedPaths.length) io.unstage?.(stagedPaths);
      giveBack();
      io.setNotice(NOT_TAKEN);
      return false;
    }
    if (inline && r.attachments == null) {
      io.setFiles(x => [...f, ...x]);
      io.setNotice(FILES_NOT_TAKEN);
    }
    return true;
  } finally {
    io.setResuming(false);
  }
}
