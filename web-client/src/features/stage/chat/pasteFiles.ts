// What a paste into a chat composer attaches (ChatView's composer and the
// new-session composer), matching the Mac composers:
// - an image on the clipboard attaches as a drop would;
// - real text beside it (a spreadsheet copy carries a picture of its cells)
//   pastes as text instead;
// - text that's blank, a lone URL (a browser's "Copy Image"), file URLs, or
//   just the copied files' own names/paths (a file-manager copy) doesn't count;
// - a clipboard image the browser named generically ("image.png") becomes
//   "pasted-image.<ext>".

export interface PasteSource {
  readonly files: ArrayLike<File>;
  getData(format: string): string;
}

const LONE_URL = /^(https?|file|data|blob):\S*$/i;

/** True when `text` is something the user means to paste as text. */
export function isRealText(text: string, files: readonly File[]): boolean {
  const lines = text.split(/\r?\n/).map(l => l.trim()).filter(Boolean);
  if (!lines.length) return false;
  if (lines.length === 1 && LONE_URL.test(lines[0])) return false;
  // GNOME's file-manager copy puts "copy" (or "cut") before its file URLs.
  const uris = /^(copy|cut)$/i.test(lines[0]) && lines.length > 1 ? lines.slice(1) : lines;
  if (uris.every(l => /^file:\S*$/i.test(l))) return false;
  const names = files.map(f => f.name).filter(Boolean);
  const isName = (l: string) => names.some(n => l === n || l.endsWith('/' + n) || l.endsWith('\\' + n));
  if (names.length && lines.every(isName)) return false;
  return true;
}

function extension(type: string): string {
  const sub = type.split('/')[1]?.split(';')[0]?.toLowerCase() ?? '';
  return sub === 'jpeg' ? 'jpg' : sub === 'svg+xml' ? 'svg' : sub || 'png';
}

/** Browsers name a pasted bitmap "image.<ext>"; give it the Mac's name. */
function named(f: File): File {
  if (!f.type.startsWith('image/') || !/^image\.[a-z0-9]+$/i.test(f.name)) return f;
  return new File([f], `pasted-image.${extension(f.type)}`, { type: f.type, lastModified: f.lastModified });
}

/** The files a paste should attach, or null to let the text paste normally. */
export function pastedFiles(cd: PasteSource): File[] | null {
  const files = Array.from(cd.files);
  if (!files.length) return null;
  if (isRealText(cd.getData('text/plain'), files)) return null;
  return files.map(named);
}
