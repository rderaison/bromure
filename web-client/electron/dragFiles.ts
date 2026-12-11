// Dragging a file out of the Files pane (FileDragOut.swift). The Mac hands
// the system a file promise and downloads on drop; Electron's
// webContents.startDrag wants a real local file before the drag starts. So
// the renderer downloads the file here first, into a private folder of its
// own, and the drag starts from that copy.
//
// Each copy belongs to the document that made it (a reload or closed window
// drops its copies) and goes some minutes after its drag started, once the
// drop target has had time to read it; the rest go when the app quits, and
// leftovers of a crashed run on the next launch.

import fs from 'node:fs';
import path from 'node:path';
import { SaveStreams } from './saveStreams';

interface Drag { owner: number; dir: string; dest: string; ready: boolean; timer?: ReturnType<typeof setTimeout> }

const PREFIX = 'bromure-drag-';
/** How long a dragged copy stays after its drag started. */
export const KEEP_AFTER_DRAG_MS = 10 * 60_000;

/** The name a dragged file gets: its last path component, never one that
 *  could leave its folder. */
export function dragFileName(name: string): string | null {
  const base = path.basename(String(name).replace(/\\/g, '/'));
  return base && base !== '.' && base !== '..' && !base.includes('\0') ? base : null;
}

export class DragFiles {
  private saves = new SaveStreams();
  private drags = new Map<number, Drag>();

  /** `root`: the folder the copies' own folders go in (the temp folder). */
  constructor(private root: string) {}

  /** A copy of a crashed run's drags is stale: they go at launch. */
  sweep() {
    let names: string[] = [];
    try { names = fs.readdirSync(this.root); } catch { return; }
    for (const n of names) if (n.startsWith(PREFIX)) rm(path.join(this.root, n));
  }

  open(owner: number, name: string): number {
    const base = dragFileName(name);
    if (!base) throw new Error('bad file name');
    const dir = fs.mkdtempSync(path.join(this.root, PREFIX));   // owner-only
    const dest = path.join(dir, base);
    let id: number;
    try { id = this.saves.open(owner, dest); } catch (e) { rm(dir); throw e; }
    this.drags.set(id, { owner, dir, dest, ready: false });
    return id;
  }

  write(owner: number, id: number, data: Uint8Array) { return this.saves.write(owner, id, data); }

  async close(owner: number, id: number) {
    const d = this.mine(owner, id);
    try { await this.saves.close(owner, id); } catch (e) { this.drop(id); throw e; }
    d.ready = true;
  }

  abort(owner: number, id: number) {
    if (!this.drags.has(id) || this.drags.get(id)!.owner !== owner) return;
    this.saves.abort(owner, id);
    this.drop(id);
  }

  /** The finished copy's path. */
  ready(owner: number, id: number): string {
    const d = this.mine(owner, id);
    if (!d.ready) throw new Error('not downloaded yet');
    return d.dest;
  }

  /** The finished copy to drag; it goes KEEP_AFTER_DRAG_MS from now. */
  started(owner: number, id: number): string {
    this.ready(owner, id);
    const d = this.mine(owner, id);
    if (d.timer) clearTimeout(d.timer);
    d.timer = setTimeout(() => this.drop(id), KEEP_AFTER_DRAG_MS);
    d.timer.unref?.();
    return d.dest;
  }

  /** Every copy of a document that's gone. */
  release(owner: number) {
    this.saves.release(owner);
    for (const [id, d] of [...this.drags]) if (d.owner === owner) this.drop(id);
  }

  /** Every copy (the app quits). */
  clear() { for (const id of [...this.drags.keys()]) this.drop(id); }

  private mine(owner: number, id: number): Drag {
    const d = this.drags.get(id);
    if (!d || d.owner !== owner) throw new Error('no such drag');
    return d;
  }

  private drop(id: number) {
    const d = this.drags.get(id);
    if (!d) return;
    this.drags.delete(id);
    if (d.timer) clearTimeout(d.timer);
    rm(d.dir);
  }
}

function rm(p: string) { try { fs.rmSync(p, { recursive: true, force: true }); } catch {} }
