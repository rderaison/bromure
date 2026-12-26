// A session on its way to another server (TeleportCrossing.swift): neither
// can reach the other, so this client, connected to both, carries the package
// across, a block at a time, and keeps nothing of it. Every op may be asked
// again after a lost answer (the servers take each one twice). It goes on
// when the window closes, and ends with the app.

import {
  readPack, readStatus, NO_ANSWER,
  type TeleportCredential, type TeleportDestination, type TeleportPack, type TeleportServer, type TeleportStatus,
} from './teleport';

type Dict = Record<string, unknown>;

/** By session. The last one's outcome stays until its window saw it. */
export const crossings = new Map<string, TeleportCrossing>();

export function forgetCrossing(session: string) {
  const c = crossings.get(session);
  if (c && over(c.status)) crossings.delete(session);
}

const over = (s: TeleportStatus) => s.phase === 'done' || s.phase === 'failed';

class Failure extends Error {}

export const didntAnswer = (server: string) =>
  `“${server}” didn’t answer. The session may have started there: check before trying again.`;

export interface CrossingStart {
  /** POST …/teleport on the session's host; null: no answer. */
  source: (body: Dict) => Promise<Dict | null>;
  server: TeleportServer;
  to: TeleportDestination;
  tool: string;
  needs: TeleportCredential[];
  required: string[];
  checked: boolean;
  title: string;
  message: string;
  run: string;
  /** How long one step is asked again, for a link that drops. */
  patienceMs?: number;
  /** For tests. */
  sleep?: (ms: number) => Promise<void>;
  now?: () => number;
}

/** The one under way for `session`, or a new one. */
export function startCrossing(session: string, o: CrossingStart): TeleportCrossing {
  const c = crossings.get(session);
  if (c && !over(c.status)) return c;
  const n = new TeleportCrossing(o);
  crossings.set(session, n);
  void n.cross();
  return n;
}

export class TeleportCrossing {
  readonly server: TeleportServer;
  readonly destination: string;
  /** A new object at each change. */
  status: TeleportStatus;
  private readonly sleep: (ms: number) => Promise<void>;
  private readonly now: () => number;
  private readonly patience: number;

  constructor(private o: CrossingStart) {
    this.server = o.server;
    this.destination = o.to.name;
    this.status = { run: o.run, to: o.to.id, phase: 'waking', percent: 0 };
    this.sleep = o.sleep ?? (ms => new Promise(r => setTimeout(r, ms)));
    this.now = o.now ?? Date.now;
    this.patience = o.patienceMs ?? 120_000;
  }

  private get run() { return this.status.run; }
  private update(p: Partial<TeleportStatus>) { this.status = { ...this.status, ...p }; }
  private there(body: Dict) { return this.server.request(this.run, body); }

  /** Asked until it's answered; an `{error}` answer ends it. */
  private async insist(ask: () => Promise<Dict | null>): Promise<Dict> {
    const end = this.now() + this.patience;
    for (;;) {
      const r = await ask();
      if (r) {
        if (typeof r.error === 'string') throw new Failure(r.error);
        return r;
      }
      if (this.now() >= end) throw new Failure(NO_ANSWER);
      await this.sleep(1000);
    }
  }

  private arrival(r: Dict): TeleportStatus {
    const s = readStatus(r);
    if (!s) throw new Failure(NO_ANSWER);
    if (s.phase === 'failed') throw new Failure(s.why ?? '');
    return s;
  }

  async cross() {
    const o = this.o, run = this.run;
    const pack = { op: 'pack', run, required: o.required, checked: o.checked };
    const arrive = { op: 'arrive', run, to: o.to.id, tool: o.tool, needs: o.needs, title: o.title, message: o.message };
    let installing = false;
    try {
      // Both wake up at once.
      let here: TeleportPack = { phase: 'waking', size: 0, sha256: '' };
      let other = this.arrival(await this.insist(() => this.there(arrive)));
      while (here.phase !== 'packed' || other.phase === 'waking') {
        if (here.phase !== 'packed') {
          const p = readPack(await this.insist(() => o.source(pack)));
          if (!p) throw new Failure(NO_ANSWER);
          here = p;
          if (p.phase === 'failed') { this.update({ required: p.required }); throw new Failure(p.why ?? ''); }
        }
        if (other.phase === 'waking') other = this.arrival(await this.insist(() => this.there({ op: 'status', run })));
        if (here.phase !== 'packed' || other.phase === 'waking') await this.sleep(500);
      }
      this.update({ phase: 'copying' });
      let offset = 0, stuck = 0;
      while (offset < here.size) {
        const at = offset;
        const block = await this.insist(() => o.source({ op: 'block', run, offset: at }));
        const data = block.data;
        if (typeof data !== 'string') throw new Failure('Interrupted reading repository.');
        const r = await this.insist(() => this.there({ op: 'put', run, offset: at, data }));
        // Where it's at there: the same place when an earlier try of this
        // block is still being written.
        const got = r.received;
        if (typeof got !== 'number' || !Number.isSafeInteger(got) || got < at || got > here.size) throw new Failure('Interrupted writing repository.');
        stuck = got === at ? stuck + 1 : 0;
        if (stuck >= 60) throw new Failure('Interrupted writing repository.');
        if (got === at) await this.sleep(1000);
        offset = got;
        this.update({ percent: Math.floor(offset * 100 / here.size) });
      }
      installing = true;
      let end = this.arrival(await this.insist(() => this.there({ op: 'install', run, sha256: here.sha256 })));
      while (end.phase !== 'done') {
        await this.sleep(500);
        end = this.arrival(await this.insist(() => this.there({ op: 'status', run })));
      }
      this.update({ session: end.session, phase: 'done' });
      await o.source({ op: 'drop', run });
    } catch (e) {
      await o.source({ op: 'drop', run });
      const last = await this.there({ op: 'drop', run });
      // Given up as it was being installed: done all the same, or not known,
      // and a second try could make a second session.
      const s = last ? readStatus(last) : null;
      if (s?.phase === 'done') { this.update({ session: s.session, phase: 'done' }); return; }
      this.update({
        why: installing && last == null ? didntAnswer(this.server.name) : e instanceof Error ? e.message : String(e),
        phase: 'failed',
      });
    }
  }
}
