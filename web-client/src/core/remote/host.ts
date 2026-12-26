// A live link to one remote Bromure (the fat-client "RemoteHostController"
// counterpart): owns the SSH connection, mirrors the server's /state via the
// push stream (deltas) with a poll fallback, and exposes the control API the
// UI calls. Everything rides one SSH connection; every request is its own
// exec channel.

import { presenceHeaders } from './presence';
import { SSHConnection, type SSHChannel, type ConnectOptions, type HostKeyInfo, type ClientKey } from '../ssh/client';
export type { HostKeyInfo } from '../ssh/client';
import { mergeState } from './statePatch';
import type { ByteStream } from '../net/stream';
import { controlRequest, controlOpenStream, inflateRaw, ControlError, lostConnection, type ControlResponse, type RequestOptions } from '../control/http';
import { ReceiveBuffer } from '../control/receive';
import { fromUtf8, utf8 } from '../ssh/wire';
import type { RemoteState } from './types';

export type LinkStatus = 'connecting' | 'connected' | 'reconnecting' | 'failed' | 'closed';

export interface HostTarget {
  id: string;            // stable id (saved host uuid or peer device id)
  name: string;          // display name ("ark", "macdev")
  username: string;
  /** Opens a fresh byte stream to the server's sshd. */
  dial: () => Promise<ByteStream>;
  /** Pinned host key fingerprint, if any. */
  pinnedFingerprint?: string;
}

export interface HostCallbacks {
  /** First connect to an unpinned host: ask the user. */
  confirmHostKey: (info: HostKeyInfo, host: HostTarget) => Promise<boolean>;
  /** The pinned key changed: warn loudly. Return true only on explicit override. */
  hostKeyChanged: (info: HostKeyInfo, host: HostTarget) => Promise<boolean>;
  /** Key auth failed: the macOS-password fallback (enrolls our key on success). */
  askPassword?: (host: HostTarget, attempt: number) => Promise<string | null>;
  /** Persist a newly-trusted host key. */
  pin: (host: HostTarget, fingerprint: string) => void;
  clientKey: () => Promise<ClientKey>;
  publicKeyLine: () => Promise<string>;
  /** The connection stopped: answer its prompts still waiting (no), so a
   *  connect suspended on one fails instead of waiting forever. */
  cancelPrompts?: () => void;
}

type Listener = () => void;

export const seg = (s: string) => encodeURIComponent(s);

/** A side SSH connection: `fwd` guest forwards, `bulk` uploads. */
export type Lane = 'fwd' | 'bulk';

export class RemoteHost {
  status: LinkStatus = 'connecting';
  statusDetail = '';
  state: RemoteState | null = null;
  /** True while the push stream is live (poll drops to a slow heartbeat). */
  pushActive = false;
  connectedAt = 0;
  /** Smoothed round-trip of cheap requests, ms. */
  rttMs = 0;
  private conn: SSHConnection | null = null;
  private listeners = new Set<Listener>();
  private stateListeners = new Set<Listener>();
  private stopped = false;
  private pollTimer: ReturnType<typeof setTimeout> | null = null;
  private streamGen = 0;
  /** States the push stream has delivered (see `pollOnce`). */
  private pushes = 0;
  /** Where a start's time went until the first state (logged once, see `mark`). */
  private timing: { t0: number; last: number; parts: string[] } | null =
    { t0: performance.now(), last: performance.now(), parts: [] };
  private mark(phase: string, done = false) {
    const t = this.timing; if (!t) return;
    const now = performance.now();
    t.parts.push(`${phase} ${Math.round(now - t.last)} ms`); t.last = now;
    if (done) {
      console.info(`[bromure] ${this.target.name}: first state after ${Math.round(now - t.t0)} ms (${t.parts.join(', ')})`);
      this.timing = null;
    }
  }
  private connecting: Promise<SSHConnection> | null = null;
  private backoff = 1000;
  /** The key was refused or the host's changed: no dial until `start`. */
  private refusal: Error | null = null;

  constructor(readonly target: HostTarget, private cb: HostCallbacks) {}

  // ── subscription (React hooks use these) ───────────────────────────────

  onChange(l: Listener): () => void { this.listeners.add(l); return () => this.listeners.delete(l); }
  onState(l: Listener): () => void { this.stateListeners.add(l); return () => this.stateListeners.delete(l); }
  private emit() { for (const l of [...this.listeners]) l(); }
  private emitState() { for (const l of [...this.stateListeners]) l(); this.emit(); }

  private setStatus(s: LinkStatus, detail = '') {
    this.status = s; this.statusDetail = detail; this.emit();
  }

  // ── lifecycle ──────────────────────────────────────────────────────────

  async start(): Promise<void> {
    this.stopped = false;
    this.refusal = null;
    await this.ensureConnection();
    this.startStateFeed();
  }

  /** The user's "Try Again" on a link that failed: from there it reconnects
   *  on its own again. */
  retry() {
    this.backoff = 1000;
    this.start().catch(() => { if (!this.stopped && !this.refusal) this.scheduleReconnect(); });
  }

  stop() {
    this.stopped = true;
    this.pushActive = false;
    this.cb.cancelPrompts?.();
    if (this.pollTimer) clearTimeout(this.pollTimer);
    this.streamGen++;
    this.conn?.close();
    this.conn = null;
    for (const side of Object.values(this.side)) { side.conn?.close(); side.conn = null; }
    this.setStatus('closed');
  }

  // ── guest forwards (the Linux desktop app's network tunnel) ────────────

  /** The side connections, opened when first needed: `fwd` for guest
   *  forwards, `bulk` for uploads. */
  private side: Record<Lane, { conn: SSHConnection | null; connecting: Promise<SSHConnection> | null }> = {
    fwd: { conn: null, connecting: null }, bulk: { conn: null, connecting: null },
  };

  /** A raw stream to a guest on the remote's workspace subnet — the server's
   *  `bromure-fatclient/1 forward <ip> <port>` (TCP) or `forward-udp <ip>`
   *  (framed datagrams). On its own SSH connection, as the Mac's "fwd" lane:
   *  bulk flows never stall the mirror's control connection, nor the reverse.
   *  The channel comes back paused: set its handlers, then `resume()`. */
  async openForward(verb: string): Promise<SSHChannel> {
    if (!/^forward (\d{1,3}\.){3}\d{1,3} \d{1,5}$|^forward-udp (\d{1,3}\.){3}\d{1,3}$/.test(verb)) {
      throw new Error('bad forward: ' + verb);
    }
    const conn = await this.ensureSideConnection('fwd');
    return conn.exec('bromure-fatclient/1 ' + verb);
  }

  private async ensureSideConnection(lane: Lane): Promise<SSHConnection> {
    const side = this.side[lane];
    if (side.conn?.isOpen) return side.conn;
    if (side.connecting) return side.connecting;
    if (this.stopped) throw new Error('disconnected');
    side.connecting = (async () => {
      // The main connection has pinned the host key and enrolled this
      // device's key: this one only checks the pin (no prompts, no password).
      await this.ensureConnection();
      const pin = this.target.pinnedFingerprint;
      // The key first: nothing may be awaited between the dial and handing
      // the stream to the SSH client (it reads the server's banner).
      const key = await this.cb.clientKey();
      const conn = await SSHConnection.connect(await this.target.dial(), {
        username: this.target.username,
        key,
        verifyHostKey: async info => !!pin && info.fingerprint === pin,
      });
      if (this.stopped) { conn.close(); throw new Error('disconnected'); }
      side.conn = conn;
      conn.onClose = () => { if (side.conn === conn) side.conn = null; };
      return conn;
    })();
    try { return await side.connecting; } finally { side.connecting = null; }
  }

  private async ensureConnection(): Promise<SSHConnection> {
    if (this.conn?.isOpen) return this.conn;
    if (this.connecting) return this.connecting;
    if (this.refusal) throw this.refusal;
    this.connecting = (async () => {
      this.setStatus(this.connectedAt ? 'reconnecting' : 'connecting');
      const key = await this.cb.clientKey();
      this.mark('key');
      let passwordAttempts = 0;
      const opts: ConnectOptions = {
        username: this.target.username,
        key,
        verifyHostKey: async info => {
          // Stopped mid-handshake (before any prompt was up to cancel): no
          // prompt now, and no key trusted.
          if (this.stopped) return false;
          const pin = this.target.pinnedFingerprint;
          if (pin) {
            if (pin === info.fingerprint) return true;
            const ok = await this.cb.hostKeyChanged(info, this.target);
            if (ok) { this.target.pinnedFingerprint = info.fingerprint; this.cb.pin(this.target, info.fingerprint); }
            return ok;
          }
          const ok = await this.cb.confirmHostKey(info, this.target);
          if (ok) { this.target.pinnedFingerprint = info.fingerprint; this.cb.pin(this.target, info.fingerprint); }
          return ok;
        },
        password: this.cb.askPassword
          ? async () => this.stopped ? null : this.cb.askPassword!(this.target, ++passwordAttempts)
          : undefined,
      };
      try {
        const stream = await this.target.dial();
        this.mark('dial');
        const conn = await SSHConnection.connect(stream, opts);
        this.mark('ssh');
        // Stopped while it connected: it's closed, not kept.
        if (this.stopped) { conn.close(); throw new Error('disconnected'); }
        this.conn = conn;
        this.connectedAt = Date.now();
        this.backoff = 1000;
        conn.onClose = err => {
          if (this.conn !== conn) return;
          this.conn = null;
          this.pushActive = false;
          if (!this.stopped) {
            this.setStatus('reconnecting', err?.message ?? '');
            this.scheduleReconnect();
          }
        };
        if (conn.authMethod === 'password') {
          // A correct password enrolls this device's key: next time is passwordless.
          const line = await this.cb.publicKeyLine();
          controlRequest(conn, 'POST', '/remote/keys', { body: { key: line } }).catch(() => {});
        }
        this.setStatus('connected');
        return conn;
      } catch (e: any) {
        if (!this.stopped && (e?.code === 'hostkey' || e?.code === 'auth')) this.refused(e);
        throw e;
      } finally {
        this.connecting = null;
      }
    })();
    return this.connecting;
  }

  /** Asking again gets the same answer (and prompts the user each time). */
  private refused(e: Error) {
    this.refusal = e;
    this.streamGen++;
    if (this.pollTimer) { clearTimeout(this.pollTimer); this.pollTimer = null; }
    this.setStatus('failed', e.message);
  }

  private scheduleReconnect() {
    const delay = this.backoff;
    this.backoff = Math.min(this.backoff * 2, 15000);
    setTimeout(async () => {
      if (this.stopped || this.conn || this.refusal) return;
      try { await this.ensureConnection(); this.startStateFeed(); }
      catch { if (!this.refusal) this.scheduleReconnect(); }
    }, delay);
  }

  // ── requests ───────────────────────────────────────────────────────────

  /** One control request. Resolves with the parsed JSON; rejects on a
   *  transport failure or (unless `allowError`) a non-2xx status. */
  async request<T = any>(method: string, path: string, body?: unknown,
                         opts: Omit<RequestOptions, 'body'> & { allowError?: boolean; statusInto?: { status?: number }; lane?: Lane } = {}): Promise<T> {
    const { statusInto, lane, ...ropts } = opts;
    const connect = () => lane ? this.ensureSideConnection(lane) : this.ensureConnection();
    const conn = await connect();
    const t0 = performance.now();
    let r: ControlResponse;
    try { r = await controlRequest(conn, method, path, { ...ropts, body }); }
    catch (e) {
      // A read whose connection went (dead, or closed under it) before any
      // answer is asked once more on a new one. Nothing that changes state
      // is ever sent twice.
      if (method !== 'GET' || !lostConnection(e) || this.stopped) throw e;
      r = await controlRequest(await connect(), method, path, { ...ropts, body });
    }
    if (statusInto) statusInto.status = r.status;
    if (method === 'GET' && (path === '/state' || path === '/health')) {
      const ms = performance.now() - t0;
      this.rttMs = this.rttMs ? this.rttMs * 0.8 + ms * 0.2 : ms;
    }
    if (!opts.allowError && (r.status < 200 || r.status >= 300)) {
      throw new ControlError(r.json?.error ?? `request failed (HTTP ${r.status})`, r.status);
    }
    return r.json as T;
  }

  /** Fire-and-forget mutation; refreshes state right after (like `send`). */
  send(method: string, path: string, body?: unknown) {
    this.request(method, path, body).then(() => this.refreshSoon()).catch(e => console.warn('send', path, e));
  }

  async openStream(method: string, path: string, body: unknown = {}, headers: Record<string, string> = {}) {
    const conn = await this.ensureConnection();
    return controlOpenStream(conn, method, path, body, headers);
  }

  /** Run a shell command in a workspace guest (transcript reads etc).
   *  `priority`: who gets the guest's next free connection first (0 nobody is
   *  looking, 1, 2 what the user just did: GuestPriority). */
  async guestExec(workspaceID: string, command: string, timeout = 20, priority = 1): Promise<string> {
    const r = await this.request<any>('POST', `/vms/${seg(workspaceID)}/exec`, { command, timeout, priority },
      { timeoutMs: (timeout + 15) * 1000, allowError: true });
    if ((r.exitCode ?? 1) !== 0 || r.error) throw new ControlError(r.stderr || r.error || 'exec failed');
    return r.stdout ?? '';
  }

  /** `lane: 'bulk'`: on the uploads' own connection, so a chat or a pane
   *  never waits behind megabytes (an upload's writes). */
  async guestFileOp(workspaceID: string, op: Record<string, unknown>, timeout = 30, lane?: Lane): Promise<any> {
    return this.request('POST', `/vms/${seg(workspaceID)}/file`, { op, timeout }, { timeoutMs: (timeout + 15) * 1000, lane });
  }

  // ── state feed ─────────────────────────────────────────────────────────

  private applyState(s: RemoteState, via = 'GET /state') {
    // Not a list of workspaces, or one its host says isn't it: keep the last
    // good state (FatClientController.apply's "degenerate").
    if (this.state && (!Array.isArray(s?.workspaces) || s.workspacesListed === false)) return;
    if (this.timing) this.mark(via, true);
    this.state = s;
    this.emitState();
  }

  /** Re-fetch /state soon (after a mutation) unless the push stream will. */
  refreshSoon() {
    if (this.pushActive) return;
    setTimeout(() => this.pollOnce(), 150);
  }

  private async pollOnce() {
    const pushes = this.pushes;
    try {
      // Stamped: the server then knows a client that can answer its
      // questions is here (presence.ts).
      const s = await this.request<RemoteState>('GET', '/state', undefined, { headers: presenceHeaders() });
      // A push that came in meanwhile is newer: this one would bring back
      // what it removed (an answered prompt).
      if (pushes === this.pushes) this.applyState(s);
    } catch {}
  }

  private startStateFeed() {
    const gen = ++this.streamGen;
    // The stream starts with a full snapshot. Give it a head start so
    // a responsive host only sends this large document once.
    this.pushActive = false;
    const loop = async () => {
      if (this.stopped || gen !== this.streamGen) return;
      if (!this.pushActive) await this.pollOnce();
      this.pollTimer = setTimeout(loop, this.pushActive ? 5000 : 750);
    };
    this.pollTimer = setTimeout(loop, 200);
    this.runPushStream(gen);
  }

  private async runPushStream(gen: number) {
    let backoff = 1000;
    while (!this.stopped && gen === this.streamGen) {
      let connected = false;
      try {
        const ch = await this.openStream('GET', '/state/subscribe', {}, { 'X-Bromure-State-Delta': '1', 'X-Bromure-Sync': '2', ...presenceHeaders() });
        if (this.stopped || gen !== this.streamGen) { ch.close(); return; }
        connected = true;
        await new Promise<void>(resolve => {
          const incoming = new ReceiveBuffer();
          let base: any = null;
          let idle: ReturnType<typeof setTimeout>;
          const arm = () => { clearTimeout(idle); idle = setTimeout(() => { ch.close(); }, 45000); };
          arm();
          let chain = Promise.resolve();
          let closed = false;
          const drop = () => { closed = true; clearTimeout(idle); ch.close(); resolve(); };
          ch.onData = d => {
            arm();
            const buf = incoming.append(d);
            const frames: { compressed: boolean; delta: boolean; payload: Uint8Array }[] = [];
            let at = 0;
            while (buf.length - at >= 4) {
              const len = ((buf[at] << 24) | (buf[at + 1] << 16) | (buf[at + 2] << 8) | buf[at + 3]) >>> 0;
              if (len < 1 || len > 32 * 1024 * 1024) return drop();
              if (buf.length - at < 4 + len) break;
              const flag = buf[at + 4];
              frames.push({ compressed: !!(flag & 1), delta: !!(flag & 2), payload: buf.slice(at + 5, at + 4 + len) });
              at += 4 + len;
            }
            incoming.consume(at);
            if (!frames.length) return;
            const lastWhole = frames.map(f => f.delta).lastIndexOf(false);
            const use = lastWhole >= 0 ? frames.slice(lastWhole) : frames;
            chain = chain.then(async () => {
              if (closed) return;
              let changed = false;
              for (const f of use) {
                const data = f.compressed ? await inflateRaw(f.payload) : f.payload;
                const obj = JSON.parse(fromUtf8(data));
                if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return drop();
                base = f.delta ? mergeState(base, obj) : obj;
                changed = true;
              }
              if (!closed && changed && gen === this.streamGen) {
                this.pushActive = true;
                this.pushes++;
                this.applyState(base, 'subscribe');
              }
            }).catch(drop);
          };
          ch.onClose = () => { closed = true; clearTimeout(idle); resolve(); };
          ch.onEOF = drop;
          ch.resume();
        });
      } catch { /* older server or link down */ }
      if (gen !== this.streamGen) return;
      if (this.pushActive && !this.stopped) void this.pollOnce();
      this.pushActive = false; this.emit();
      if (this.stopped) return;
      backoff = connected ? 1000 : Math.min(backoff * 2, 30000);
      await new Promise(r => setTimeout(r, backoff));
    }
  }
}

// ── terminal attach (framed PTY over an exec stream) ─────────────────────

export const PTY = { data: 0, resize: 1, exit: 2, eof: 3 } as const;

export function ptyFrame(type: number, payload: Uint8Array): Uint8Array {
  const out = new Uint8Array(5 + payload.length);
  out[0] = type;
  out[1] = (payload.length >>> 24) & 0xff; out[2] = (payload.length >>> 16) & 0xff;
  out[3] = (payload.length >>> 8) & 0xff;  out[4] = payload.length & 0xff;
  out.set(payload, 5);
  return out;
}

export interface TerminalSink {
  write(data: Uint8Array): void;
  exited(code: number | null): void;
  disconnected(err?: Error): void;
}

/** One interactive terminal on a workspace tmux window. */
export class TerminalAttach {
  private ch: Awaited<ReturnType<RemoteHost['openStream']>> | null = null;
  private closed = false;
  constructor(private host: RemoteHost, readonly vmID: string, readonly windowIndex: number) {}

  async open(cols: number, rows: number, sink: TerminalSink) {
    const ch = await this.host.openStream('POST', `/vms/${seg(this.vmID)}/exec`, {
      command: '', interactive: true, cols, rows,
      view: crypto.randomUUID().toUpperCase(), window: this.windowIndex, guiConsent: true,
    });
    if (this.closed) { ch.close(); return; }
    this.ch = ch;
    const incoming = new ReceiveBuffer();
    ch.onData = d => {
      const buf = incoming.append(d);
      let at = 0;
      while (buf.length - at >= 5) {
        const type = buf[at];
        const len = ((buf[at + 1] << 24) | (buf[at + 2] << 16) | (buf[at + 3] << 8) | buf[at + 4]) >>> 0;
        if (len > 16 * 1024 * 1024) { ch.close(); return; }   // no PTY frame is this big: a broken stream
        if (buf.length - at < 5 + len) break;
        const payload = buf.subarray(at + 5, at + 5 + len);
        if (type === PTY.data && len) sink.write(payload.slice());
        else if (type === PTY.exit) {
          const code = len >= 4 ? ((payload[0] << 24) | (payload[1] << 16) | (payload[2] << 8) | payload[3]) : null;
          sink.exited(code);
        }
        at += 5 + len;
      }
      incoming.consume(at);
    };
    ch.onClose = () => { this.ch = null; if (!this.closed) sink.disconnected(); };
    ch.resume();
  }
  input(data: string | Uint8Array) {
    this.ch?.write(ptyFrame(PTY.data, typeof data === 'string' ? utf8(data) : data));
  }
  resize(cols: number, rows: number) {
    const p = new Uint8Array([(cols >> 8) & 0xff, cols & 0xff, (rows >> 8) & 0xff, rows & 0xff]);
    this.ch?.write(ptyFrame(PTY.resize, p));
  }
  close() { this.closed = true; this.ch?.close(); this.ch = null; }
}
