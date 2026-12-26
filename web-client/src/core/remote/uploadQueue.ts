// One queue for every copy into a machine the app makes — all drops, all
// windows' panes, a chat's files — two at a time, the rest in the order they
// were dropped (the Mac's UploadQueue). Dropping 30 files starts two; each
// one that ends starts the next.
//
// A job's progress is its own: `subscribe`/`snapshot` per job, so a row that
// shows it redraws alone. The queue's own listeners hear only of jobs coming,
// going, starting or ending.

import { UploadStopped } from './upload';

export type UploadPhase =
  | 'queued'      // waiting for a free place
  | 'copying'
  | 'waiting'     // link trouble: sent again once it answers
  | 'finishing'   // all sent: unpacking, or moving into place
  | 'failed'      // stays until dismissed
  | 'done' | 'stopped';

export interface UploadSnapshot {
  phase: UploadPhase;
  /** Bytes sent (of the source: a folder counts its files' bytes). */
  sent: number;
  total: number;
  error?: string;
  /** Bytes a second over the last while, when known. */
  rate?: number;
  /** Its first op is booting the workspace (dropped while it was off). */
  starting?: boolean;
}

/** Where the copy goes, for the panes that show it. */
export interface UploadTarget {
  /** The host's id (RemoteHost.target.id). */
  host: string;
  workspaceID: string;
  /** The guest path the file or folder ends up at. */
  dest: string;
  /** What the copy is for: the Files pane shows its own only. */
  kind: 'files' | 'chat' | 'start';
  /** A folder (its archive, unpacked there). */
  isDir?: boolean;
}

export interface UploadContext {
  signal: AbortSignal;
  progress(sent: number): void;
  waiting(on: boolean): void;
  finishing(): void;
  /** The workspace is being started for it: until its first op is answered. */
  starting(on: boolean): void;
}

export interface UploadSpec {
  name: string;
  total: number;
  target: UploadTarget;
  run(ctx: UploadContext): Promise<void>;
}

const RATE_WINDOW_MS = 20_000;

export class UploadJob {
  readonly id = crypto.randomUUID();
  readonly name: string;
  readonly target: UploadTarget;
  /** Settles once the copy has really ended — done, failed, or stopped
   *  with what it wrote cleaned up — never before (never rejects). A stop
   *  shows at once; this waits for the piece on its way. */
  readonly done: Promise<UploadSnapshot>;
  private started = false;
  private snap: UploadSnapshot;
  private listeners = new Set<() => void>();
  private abort = new AbortController();
  private samples: { t: number; sent: number }[] = [];
  private settle!: (s: UploadSnapshot) => void;

  constructor(private spec: UploadSpec, private queue: UploadQueue, private now: () => number) {
    this.name = spec.name;
    this.target = spec.target;
    this.snap = { phase: 'queued', sent: 0, total: spec.total };
    this.done = new Promise(r => { this.settle = r; });
  }

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  snapshot = () => this.snap;
  get phase() { return this.snap.phase; }
  get active() { return this.snap.phase !== 'failed' && this.snap.phase !== 'done' && this.snap.phase !== 'stopped'; }

  private set(p: Partial<UploadSnapshot>) {
    const before = this.snap.phase;
    this.snap = { ...this.snap, ...p };
    for (const l of [...this.listeners]) l();
    if (p.phase && p.phase !== before) this.queue.changed();
  }

  /** Stop Copying: a queued job just leaves; a running one stops after the
   *  piece on its way, and its partial file is removed. */
  stop() {
    if (!this.active) return;
    this.abort.abort();
    this.finish({ phase: 'stopped' });
    if (!this.started) this.settle(this.snap);
  }

  /** A failure, read: it leaves the list. */
  dismiss() {
    if (this.snap.phase === 'failed') this.queue.remove(this);
  }

  /** Bytes still to go, s, from the rate. */
  secondsLeft(): number | undefined {
    const r = this.snap.rate;
    if (!r || r <= 0) return undefined;
    return Math.max(0, (this.snap.total - this.snap.sent) / r);
  }

  private finish(p: Partial<UploadSnapshot>) {
    if (!this.active) return;
    this.set(p);
    if (p.phase !== 'failed') this.queue.remove(this);
    this.queue.released(this);
  }

  /** @internal — the queue starts it. */
  async start() {
    if (!this.active) return;
    this.started = true;
    this.set({ phase: 'copying' });
    const ctx: UploadContext = {
      signal: this.abort.signal,
      progress: sent => {
        if (!this.active) return;
        const t = this.now();
        this.samples.push({ t, sent });
        while (this.samples.length > 2 && t - this.samples[0].t > RATE_WINDOW_MS) this.samples.shift();
        const a = this.samples[0];
        const rate = t - a.t >= 1000 ? (sent - a.sent) / ((t - a.t) / 1000) : this.snap.rate;
        this.set({ sent, rate });
      },
      waiting: on => {
        if (!this.active) return;
        // A wait isn't the link's speed: the rate starts again after it.
        this.samples = [];
        this.set({ phase: on ? 'waiting' : 'copying', rate: on ? undefined : this.snap.rate });
      },
      finishing: () => { if (this.active) this.set({ phase: 'finishing' }); },
      starting: on => { if (this.active && !!this.snap.starting !== on) this.set({ starting: on }); },
    };
    try {
      await this.spec.run(ctx);
      this.finish({ phase: 'done', sent: this.snap.total });
    } catch (e) {
      if (e instanceof UploadStopped || this.abort.signal.aborted) this.finish({ phase: 'stopped' });
      else this.finish({ phase: 'failed', error: String((e as any)?.message ?? e) });
    } finally {
      this.settle(this.snap);
    }
  }
}

export class UploadQueue {
  /** Queued, running, and failed (until dismissed), in drop order. */
  jobs: UploadJob[] = [];
  private running = new Set<UploadJob>();
  private listeners = new Set<() => void>();
  private version = 0;

  constructor(readonly concurrency = 2, private now: () => number = () => Date.now()) {}

  subscribe = (l: () => void) => { this.listeners.add(l); return () => { this.listeners.delete(l); }; };
  /** Changes whenever a job comes, goes, or changes phase. */
  snapshot = () => this.version;

  add(spec: UploadSpec): UploadJob {
    const job = new UploadJob(spec, this, this.now);
    this.jobs = [...this.jobs, job];
    this.changed();
    this.pump();
    return job;
  }

  /** Jobs of one target, for a pane or a composer. */
  of(f: (t: UploadTarget) => boolean): UploadJob[] { return this.jobs.filter(j => f(j.target)); }

  /** @internal */
  changed() { this.version++; for (const l of [...this.listeners]) l(); }
  /** @internal */
  remove(job: UploadJob) {
    if (!this.jobs.includes(job)) return;
    this.jobs = this.jobs.filter(j => j !== job);
    this.changed();
  }
  /** @internal — a job ended (or was stopped): its place goes to the next. */
  released(job: UploadJob) {
    if (this.running.delete(job)) this.pump();
  }

  private pump() {
    for (const job of this.jobs) {
      if (this.running.size >= this.concurrency) return;
      if (job.phase !== 'queued') continue;
      this.running.add(job);
      void job.start();
    }
  }
}

/** The app's one queue. */
export const uploadQueue = new UploadQueue(2);
