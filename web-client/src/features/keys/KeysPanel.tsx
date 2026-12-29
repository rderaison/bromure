// The session keys pill and its panel (session-keys.md; SessionKeysView.swift,
// whose layout and words this follows): next to the machine's name in a
// session's toolbar, up to three kinds of key and how many there are; a
// click, or ⌃⌘K (Ctrl+Alt+K off macOS), opens the panel with its paste field
// focused.
//
// A pasted secret never shows: the field takes the paste itself and lets
// nothing land in it; it's read (pasteReader.ts), sent, and dropped. It never
// goes to a log, a stored value or an error text.

import React, { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from 'react';
import { createPortal } from 'react-dom';
import type { RemoteHost } from '../../core/remote/host';
import { isMac } from '../../platform';
import { SF } from '../../ui/icons';
import { cx, Spinner, useMenu, type MenuItem } from '../../ui/kit';
import { composing } from '../../ui/keys';
import { openSurface } from '../sidebar/actions';
import { keysStore, type ChangeResult, type KeyOffer, type KeysAnswer, type KeysStore, type SessionKey } from './keysStore';
import { LONGEST, NOTE_TEXT, readPaste, type KeyKind, type NewKey, type Note, type UnknownKey } from './pasteReader';
import './keys.css';

export const KEYS_SHORTCUT = isMac ? '⌃⌘K' : 'Ctrl+Alt+K';

/** CredentialEditorType's symbols; KeyTile's colours. */
const SYMBOL: Record<KeyKind, string> = {
  agents: 'sparkles', git: 'arrow.triangle.branch', ssh: 'key.fill', aws: 'server.rack', digitalOcean: 'cloud.fill',
  linear: 'line.diagonal', twilio: 'phone.fill', kubernetes: 'shippingbox.fill', docker: 'shippingbox.fill',
  database: 'cylinder.split.1x2.fill', manual: 'key.horizontal.fill',
};
const COLOR: Partial<Record<KeyKind, string>> = {
  aws: '#B8530C', database: '#0E6E83', linear: '#5B50C8', digitalOcean: '#1261C9', docker: '#1261C9', kubernetes: '#1261C9',
  twilio: '#C22B3B', agents: '#8A4FBF',
};

export function KeyTile({ kind, size = 26 }: { kind: KeyKind; size?: number }) {
  return (
    <span className={cx('sk-tile', kind === 'git' && 'git')} aria-hidden
          style={{ width: size, height: size, borderRadius: size * 0.27, ...(COLOR[kind] ? { background: COLOR[kind] } : {}) }}>
      <SF name={SYMBOL[kind] ?? 'key.horizontal.fill'} size={Math.round(size * 0.52)} color="#fff" />
    </span>
  );
}

/** Up to three, each kind once. */
export function pillKinds(keys: SessionKey[]): KeyKind[] {
  const out: KeyKind[] = [];
  for (const k of keys) if (!out.includes(k.kind)) out.push(k.kind);
  return out.slice(0, 3);
}

/** The pill, for the workspace of the session on show. Nothing while it's
 *  unknown, on a 404 (an older server) or when it can't be read. */
export function KeysPill({ host, profileID, sessionID }: { host: RemoteHost; profileID: string; sessionID: string }) {
  const store = keysStore(host, profileID);
  const st = useSyncExternalStore(store.subscribe, store.snapshot);
  const [open, setOpen] = useState(false);
  const btn = useRef<HTMLButtonElement>(null);
  // When a session is shown (another one too: it may be a minute later).
  useEffect(() => { void store.load(true); setOpen(false); }, [store, sessionID]);
  useEffect(() => {
    const onOpen = (e: Event) => {
      const d = (e as CustomEvent<{ what?: string }>).detail;
      if (d?.what === 'session-keys' && store.snapshot().k === 'ok') setOpen(o => !o);
    };
    window.addEventListener('bromure:open', onOpen);
    return () => window.removeEventListener('bromure:open', onOpen);
  }, [store]);
  if (st.k !== 'ok') return null;
  const { keys, restart } = st.data;
  return (
    <>
      <button ref={btn} className={cx('sk-pill', open && 'open')} onClick={() => setOpen(o => !o)}
              title={`Keys of this workspace: see them, or paste one (${KEYS_SHORTCUT})`}
              aria-label={`Keys: ${keys.length}${restart ? '. Restart the workspace to use the new key' : ''}`}>
        {keys.length === 0
          ? <span className="sk-pill-key"><SF name="key.horizontal" size={12} /></span>
          : <span className="sk-stack">{pillKinds(keys).map((k, i) => <span key={k} style={{ zIndex: 3 - i }}><KeyTile kind={k} size={17} /></span>)}</span>}
        <span className="sk-count">{keys.length}</span>
        {restart && <span className="sk-dot" />}
      </button>
      {open && btn.current && <KeysPanel store={store} data={st.data} profileID={profileID} host={host}
                                         later={st.later} onLater={() => store.putOff()}
                                         anchor={btn.current} onClose={() => setOpen(false)} />}
    </>
  );
}

type Notice =
  | { k: 'added'; names: string[]; refs: string[] }
  | { k: 'removed'; name: string }
  | { k: 'exists'; names: string[] }
  | { k: 'note'; note: Note }
  | { k: 'failed'; why: string };

/** "A", "A and B", "A, B, and C" (Foundation's list format, as the Mac). */
export const nameList = (names: string[]) => names.length <= 2 ? names.join(' and ')
  : `${names.slice(0, -1).join(', ')}, and ${names[names.length - 1]}`;
const VARIABLE = /^[A-Za-z_][A-Za-z0-9_]*$/;

export function KeysPanel({ store, data, profileID, host, later, onLater, anchor, onClose }: {
  store: KeysStore; data: KeysAnswer; profileID: string; host: RemoteHost; later: boolean; onLater: () => void; anchor: HTMLElement; onClose: () => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const field = useRef<HTMLInputElement>(null);
  const siteField = useRef<HTMLInputElement>(null);
  const menu = useMenu();
  const [pos, setPos] = useState({ left: 0, top: 0 });
  const [notice, setNotice] = useState<Notice | null>(null);
  const [busy, setBusy] = useState(false);
  // Secrets waiting for the user (Replace?, which website?): in refs only,
  // never in state that renders, dropped when answered or with the panel.
  const refused = useRef<NewKey[]>([]);
  const unknownQueue = useRef<UnknownKey[]>([]);
  const [unknown, setUnknown] = useState<{ variable: string; more: number } | null>(null);
  const [site, setSite] = useState('');
  const [variable, setVariable] = useState('');

  useEffect(() => { void store.load(true); field.current?.focus(); }, [store]);
  useEffect(() => () => { refused.current = []; unknownQueue.current = []; }, []);

  useLayoutEffect(() => {
    const el = ref.current; if (!el) return;
    const a = anchor.getBoundingClientRect(), r = el.getBoundingClientRect();
    const left = Math.max(6, Math.min(a.left + a.width / 2 - r.width / 2, window.innerWidth - r.width - 6));
    if (left !== pos.left || a.bottom + 8 !== pos.top) setPos({ left, top: a.bottom + 8 });
  });

  useEffect(() => {
    const onDown = (e: MouseEvent) => {
      const t = e.target as HTMLElement;
      if (ref.current?.contains(t) || anchor.contains(t) || t.closest?.('.menu')) return;
      onClose();
    };
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape' && !document.querySelector('.menu')) onClose(); };
    const t = setTimeout(() => window.addEventListener('mousedown', onDown), 0);
    window.addEventListener('keydown', onKey);
    return () => { clearTimeout(t); window.removeEventListener('mousedown', onDown); window.removeEventListener('keydown', onKey); };
  }, [anchor, onClose]);

  const showUnknown = () => {
    const u = unknownQueue.current[0];
    setUnknown(u ? { variable: u.variable, more: unknownQueue.current.length - 1 } : null);
    setSite(''); setVariable(u?.variable ?? '');
    if (u) setTimeout(() => siteField.current?.focus(), 0);
  };

  /** A change, and what it says (SessionKeysModel.run). */
  const run = async (send: () => Promise<ChangeResult>, keys: NewKey[], what: 'add' | 'replace' | 'copy' | 'remove'): Promise<boolean> => {
    setBusy(true);
    const replaced = what === 'replace' && notice?.k === 'exists' ? notice.names : [];
    setNotice(null);
    refused.current = [];
    try {
      const r = await send();
      if (r.k === 'ok') {
        const names = r.added.map(id => r.data.keys.find(k => k.ref === id)?.title).filter((x): x is string => !!x);
        // What was there before is gone: nothing to go back to.
        if (replaced.length) setNotice({ k: 'added', names: [...replaced, ...names], refs: [] });
        else if (what !== 'remove') setNotice({ k: 'added', names, refs: r.added });
        return true;
      }
      if (r.k === 'exists') {
        refused.current = keys;
        setNotice({ k: 'exists', names: r.titles });
        // Asked again as a replacement, which then is what counts.
        const before = unknownQueue.current.length;
        unknownQueue.current = unknownQueue.current.filter(u => !keys.some(k => k.secret === u.secret));
        if (unknownQueue.current.length !== before) showUnknown();
      } else setNotice({ k: 'failed', why: r.message });
      return false;
    } finally { setBusy(false); }
  };

  const take = async (text: string) => {
    if (busy) return;
    const p = readPaste(text);
    setNotice(null); refused.current = []; unknownQueue.current = [];
    let said = false;
    if (p.keys.length) { await run(() => store.add(p.keys, false), p.keys, 'add'); said = true; }
    unknownQueue.current = p.unknown;
    showUnknown();
    if (p.note && !said) setNotice({ k: 'note', note: p.note });
  };

  const onPaste = (e: React.ClipboardEvent<HTMLInputElement>) => {
    e.preventDefault();               // nothing of it lands in the field
    const file = [...e.clipboardData.files][0];
    if (file) { void readFile(file); return; }
    void take(e.clipboardData.getData('text/plain'));
  };
  const onFieldKey = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key !== 'Enter' || composing(e)) return;
    const el = e.currentTarget, text = el.value;
    el.value = '';
    if (text) void take(text);
  };
  /** A .env or kubeconfig dropped on the panel (or a copied file). */
  const readFile = async (f: File) => { if (f.size <= LONGEST) void take(await f.text()); };
  const onDrop = (e: React.DragEvent) => {
    const f = e.dataTransfer.files[0];
    if (!f) return;
    e.preventDefault();
    void readFile(f);
  };

  const replace = () => { const keys = refused.current; if (keys.length) void run(() => store.add(keys, true), keys, 'replace'); };
  const cancelReplace = () => { refused.current = []; setNotice(null); };

  const addUnknown = async () => {
    const u = unknownQueue.current[0];
    const sites = site.split(/[ ,]+/).map(s => s.trim()).filter(Boolean);
    const name = variable.trim();
    if (!u || !sites.length || !name || busy) return;
    const key: NewKey = { kind: 'manual', secret: u.secret, variable: name, name, hosts: sites };
    if (await run(() => store.add([key], false), [key], 'add')) {
      unknownQueue.current = unknownQueue.current.filter(x => x !== u);
      showUnknown();
    }
  };
  const skipUnknown = () => { unknownQueue.current.shift(); showUnknown(); };

  const undo = async () => {
    if (notice?.k !== 'added' || busy) return;
    const refs = notice.refs;
    setBusy(true);
    try {
      const r = await store.undo(refs);
      setNotice(r && r.k !== 'ok' ? { k: 'failed', why: r.k === 'error' ? r.message : 'The host didn’t answer.' } : null);
    } finally { setBusy(false); }
  };

  const remove = async (k: SessionKey) => {
    if (busy) return;
    if (await run(() => store.remove(k.ref), [], 'remove')) setNotice({ k: 'removed', name: k.title });
  };
  const copy = (o: KeyOffer) => { if (!busy) void run(() => store.copy(o), [], 'copy'); };

  const settings = () => { onClose(); openSurface('settings', { profileID, category: 'credentials' }); };
  const restartNow = () => {
    onClose();
    host.request('POST', `/vms/${encodeURIComponent(profileID)}/reboot`, { mode: 'soft' })
      .then(() => { host.refreshSoon(); void store.load(true); }, () => {});
  };

  const rowMenu = (e: React.MouseEvent, k: SessionKey) => {
    e.preventDefault();
    const items: MenuItem[] = [{ label: 'Settings…', icon: 'gearshape', action: settings }];
    if (k.removable) items.push({ label: 'Remove', icon: 'trash', destructive: true, action: () => void remove(k) });
    if (e.type === 'contextmenu') menu(e, items);
    else { const r = (e.currentTarget as HTMLElement).getBoundingClientRect(); menu(new DOMRect(r.left, r.bottom, r.width, 0), items); }
  };

  const showRestart = data.restart && !later;
  const canAdd = !!site.trim() && VARIABLE.test(variable.trim()) && !busy;

  return createPortal(
    <div ref={ref} className="sk-panel" style={pos} role="dialog" aria-label={`Keys of ${data.name}`}
         onDragOver={e => { if (e.dataTransfer.types.includes('Files')) e.preventDefault(); }} onDrop={onDrop}>
      <div className="sk-field">
        <SF name="key.horizontal" size={12} />
        <input ref={field} type="password" autoComplete="off" spellCheck={false} placeholder="Paste a key, .env or kubeconfig"
               aria-label="Paste a key, .env or kubeconfig" onPaste={onPaste} onKeyDown={onFieldKey} />
        {busy ? <Spinner size={12} /> : <kbd>{isMac ? '⌘V' : 'Ctrl+V'}</kbd>}
      </div>

      {notice && <NoticeLine notice={notice} busy={busy} onUndo={() => void undo()} onReplace={replace} onCancel={cancelReplace} />}

      {unknown && (
        <div className="sk-unknown">
          <div className="sk-unknown-title">{unknown.variable ? `Which website is ${unknown.variable} for?` : 'Which website is this key for?'}</div>
          <input ref={siteField} className="sk-input" placeholder="api.example.com" value={site} spellCheck={false} autoComplete="off"
                 onChange={e => setSite(e.target.value)} onKeyDown={e => { if (e.key === 'Enter' && !composing(e)) void addUnknown(); }} />
          <input className="sk-input" placeholder="Variable, like EXAMPLE_API_KEY" value={variable} spellCheck={false} autoComplete="off"
                 onChange={e => setVariable(e.target.value)} onKeyDown={e => { if (e.key === 'Enter' && !composing(e)) void addUnknown(); }} />
          <div className="sk-unknown-foot">
            <span className="sk-caption">It’s only ever sent there.</span>
            {unknown.more > 0 && <span className="sk-caption">{unknown.more} more</span>}
            <button className="sk-btn" onClick={skipUnknown}>Skip</button>
            <button className="sk-btn prominent" disabled={!canAdd} onClick={() => void addUnknown()}>Add Key</button>
          </div>
        </div>
      )}

      {showRestart && (
        <div className="sk-restart">
          <div className="sk-restart-label"><SF name="arrow.clockwise.circle.fill" size={13} /> Restart the workspace to use the new key</div>
          <div className="sk-restart-buttons">
            <button className="sk-btn" onClick={onLater}>Later</button>
            <button className="sk-btn prominent" onClick={restartNow}>Restart Now</button>
          </div>
        </div>
      )}

      {data.keys.length === 0
        ? <div className="sk-empty">No keys yet. Paste one: the agent can use it, and never sees it.</div>
        : (
          <div className={cx('sk-list', data.keys.length > 7 && 'scroll')}>
            {data.keys.map(k => (
              <div key={k.ref} className="sk-row" onContextMenu={e => rowMenu(e, k)}>
                <KeyTile kind={k.kind} />
                <div className="sk-row-text">
                  <div className="sk-title">{k.title}</div>
                  {k.hosts.length > 0 && !(k.hosts.length === 1 && k.hosts[0] === k.title) && <div className="sk-sub">{k.hosts.join(', ')}</div>}
                </div>
                {k.asks && <span className="sk-asks"><SF name="shield" size={11} /> Asks first</span>}
                <button className="sk-more" aria-label={k.title} onClick={e => rowMenu(e, k)}><SF name="ellipsis" size={12} /></button>
              </div>
            ))}
          </div>
        )}

      {data.offers.length > 0 && (
        <div className="sk-offers">
          <div className="sk-section">Add in one click</div>
          {data.offers.map(o => (
            <button key={`${o.from} ${o.ref}`} className="sk-chip" disabled={busy} onClick={() => copy(o)}>
              <KeyTile kind={o.kind} size={18} /><b>{o.title}</b><span>from {o.workspace}</span>
            </button>
          ))}
        </div>
      )}

      <div className="sk-foot">
        <span>Every session in {data.name} uses these. The VM only gets stand-ins.</span>
        <button className="sk-link" onClick={settings}>All Settings…</button>
      </div>
    </div>, document.body);
}

function NoticeLine({ notice, busy, onUndo, onReplace, onCancel }: {
  notice: Notice; busy: boolean; onUndo: () => void; onReplace: () => void; onCancel: () => void;
}) {
  const line = (icon: string, tint: string, text: string, actions?: React.ReactNode) => (
    <div className="sk-notice">
      <SF name={icon} size={12} color={tint} />
      <span>{text}</span>
      {actions && <span className="sk-notice-actions">{actions}</span>}
    </div>
  );
  switch (notice.k) {
    case 'added':
      return line('checkmark.circle.fill', 'var(--green)', notice.names.length ? `Added ${nameList(notice.names)}` : 'It’s here already.',
        notice.refs.length > 0 && <button className="sk-btn" disabled={busy} onClick={onUndo}>Undo</button>);
    case 'removed': return line('checkmark.circle.fill', 'var(--green)', `Removed ${notice.name}`);
    case 'exists':
      return line('arrow.triangle.2.circlepath', 'var(--orange)', `Replace ${nameList(notice.names)}? This workspace has another one.`,
        <><button className="sk-btn" disabled={busy} onClick={onCancel}>Cancel</button><button className="sk-btn" disabled={busy} onClick={onReplace}>Replace</button></>);
    case 'note': return line('info.circle.fill', 'var(--label-secondary)', NOTE_TEXT[notice.note]);
    case 'failed': return line('exclamationmark.triangle.fill', 'var(--orange)', notice.why);
  }
}
