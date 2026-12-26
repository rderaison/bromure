import {ModReader} from './ModAssets';
import {ModSession, ModShelf, ModDashboard} from './ModPanel';
// BeautifiedSessionView (the live chat) and SessionRestView (a paused /
// archived session's read-back + "your next message picks it up"), with the
// ChatComposer, the "/" command palette and "@" mentions, file drops/paste,
// and the strip of messages that couldn't be typed.

import React, { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { useDraft } from './drafts';
import { resumeWithFiles as resumeFiles } from './resumeFiles';
import { SF } from '../../../ui/icons';
import { cx, Spinner } from '../../../ui/kit';
import { useHostCtx } from '../../../app/hostContext';
import { useRemote } from '../../../app/store';
import type { AgentSession } from '../../../core/remote/types';
import type { TranscriptItem } from '../transcript/types';
import { ChatModel, dropImagePaths, notStagedText } from './model';
import { StagingChips } from './StagingChips';
import { runState, vmFor, workspaceFor } from '../../machines/util';
import { layoutRows, isActivity, isHostAside, switchboardStrip, type Row, type LongMessage, type TurnChanges } from './rows';
import { equal } from '../transcript/identity';
import { analyzeSwitchboard, switchboardAliases, itemsIn, effectiveFilter, threadHeaders, threadInk, type ThreadedConversation, type SwitchboardThread } from './switchboard';
import { appearance } from '../../../app/appearance';
import {
  TranscriptItemView, ActivityGroupView, TurnChangesView, QuestionBatchCard, ThinkingRow, StreamingCaret, LongMessageBar, TodoListView,
} from './ItemViews';
import { roundKey, takesWords } from '../../inbox/model';
import { matchCommands, peerCandidates, mentionQuery, matchMentions, completeMention, type SlashCommand } from './slash';
import { sessionCommand, openSurface, workspaceActions } from '../../sidebar/actions';
import { isArchived, isQuiet } from '../../sidebar/model';
import { isMod } from '../../../platform';
import { ScratchTerminalDrawer } from '../../terminal/ScratchTerminalDrawer';
import { pastedFiles } from './pasteFiles';
import { applyMonoTrack } from '../../../ui/monoTrack';
import { shownQueued, offersEdit, offersDelete, queuedIcon, queuedStatus, type QueuedRow } from './queue';
import {
  timeMarkers, firstNewRow, scrubDate, scrubLabel, ChatSeenStore, ChatArrivalTracker, sameSummary, SCRUB_HIDE_MS,
  type TimeMarker, type UnseenSummary,
} from './indicators';
import { TimeMarkerRow, NewDivider, WhileAwayPanel, ScrubLabel, JumpToLatest, UnresponsiveBanner, usePresence, NEW_DIVIDER_ID } from './IndicatorViews';
import './chat.css';
import { composing } from '../../../ui/keys';
import { SubagentsPanel } from './SubagentsPanel';
import { lastPrompt } from './subagents';

/** The chat root's ref: code keeps SF Mono's columns. */
const chatMonoTrack = (el: HTMLElement | null) => applyMonoTrack(el, '--chat-mono-track');

// ── Model hook ──────────────────────────────────────────────────────────

const models = new Map<string, { m: ChatModel; refs: number }>();
/** One model per session+mode, shared by every view of it (a room's cell
 *  and its composer), polling while any is mounted. */
function useChatModel(sessionID: string, mode: 'live' | 'copy'): ChatModel {
  const { host } = useHostCtx();
  const key = host.target.id + ':' + sessionID + ':' + mode;
  const m = useMemo(() => {
    let x = models.get(key);
    if (!x) {
      x = { m: new ChatModel(host, sessionID, mode, () => host.state?.agentSessions?.find(s => s.id === sessionID)), refs: 0 };
      models.set(key, x);
    }
    return x.m;
  }, [key, host, sessionID, mode]);
  useEffect(() => {
    const e = models.get(key) ?? { m, refs: 0 };
    models.set(key, e);
    e.refs++;
    m.start();
    return () => { if (--e.refs <= 0) { m.stop(); models.delete(key); } };
  }, [m, key]);
  return m;
}

// ── Scroll that follows the tail ────────────────────────────────────────

function useTailFollow(dep: unknown) {
  const ref = useRef<HTMLDivElement>(null);
  const sticky = useRef(true);
  // At the tail, within a slack (a third of a small pane): no "Jump to latest".
  const [pinned, setPinned] = useState(true);
  const auto = useRef(false);
  const judge = (el: HTMLDivElement) => {
    const below = el.scrollHeight - el.scrollTop - el.clientHeight;
    setPinned(el.clientHeight <= 0 || below <= Math.min(160, el.clientHeight / 3));
  };
  useLayoutEffect(() => {
    const el = ref.current;
    if (el && sticky.current) el.scrollTop = el.scrollHeight;
  }, [dep]);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    const onScroll = () => {
      // A smooth scroll to the end runs through the slack: it stays following.
      if (!auto.current) sticky.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
      judge(el);
    };
    const end = () => { auto.current = false; };
    const ro = new ResizeObserver(() => { if (sticky.current) el.scrollTop = el.scrollHeight; judge(el); });
    el.addEventListener('scroll', onScroll);
    el.addEventListener('scrollend', end);
    ro.observe(el);
    if (el.firstElementChild) ro.observe(el.firstElementChild);
    return () => { el.removeEventListener('scroll', onScroll); el.removeEventListener('scrollend', end); ro.disconnect(); };
  }, []);
  const toTail = () => {
    const el = ref.current;
    if (!el) return;
    sticky.current = true;
    auto.current = true;
    el.scrollTo({ top: el.scrollHeight, behavior: 'smooth' });
  };
  const release = () => { sticky.current = false; };
  return { ref, sticky, pinned, toTail, release };
}

const seenStore = new ChatSeenStore();
/** What was just sent to a quiet session, shown at the end of its
 *  conversation until the live chat takes over (SessionHome.quietEcho). */
const quietEcho = new Map<string, string>();

/** The floating day · time label while scrolling back (ScrubLabelState). */
function useScrubLabel(scroller: React.RefObject<HTMLDivElement | null>, sticky: React.MutableRefObject<boolean>, enabled: boolean) {
  const [label, setLabel] = useState<string | null>(null);
  useEffect(() => {
    const el = scroller.current;
    if (!el || !enabled) return;
    let hide: ReturnType<typeof setTimeout> | undefined;
    let lastTop = el.scrollTop;
    const on = () => {
      const moved = Math.abs(el.scrollTop - lastTop) > 0.5;
      lastTop = el.scrollTop;
      if (sticky.current) { setLabel(null); return; }
      if (!moved) return;
      const top = el.getBoundingClientRect().top;
      let at: number | undefined, first: number | undefined;
      for (const r of el.querySelectorAll<HTMLElement>('[data-ts]')) {
        const box = r.getBoundingClientRect();
        if (box.bottom < top) { at = +r.dataset.ts!; continue; }
        const y = box.top - top;
        if (first == null) first = +r.dataset.ts!;
        if (y <= 12) at = +r.dataset.ts!; else break;
      }
      const d = at ?? first;
      if (d != null) setLabel(scrubLabel(d));
      clearTimeout(hide);
      hide = setTimeout(() => setLabel(null), SCRUB_HIDE_MS);
    };
    el.addEventListener('scroll', on);
    return () => { el.removeEventListener('scroll', on); clearTimeout(hide); };
  }, [scroller, sticky, enabled]);
  return label;
}

// ── Transcript rows ─────────────────────────────────────────────────────

function Rows({ items, working, model, conv, onPick, indicators, newSince }: {
  items: TranscriptItem[]; working: boolean; model: ChatModel; conv?: { c: ThreadedConversation; filtered: boolean } | null; onPick?: (id: string) => void;
  /** The day / pause markers and the "New" divider (the live chat, not a read-back). */
  indicators?: boolean; newSince?: number | null;
}) {
  const dark = useSyncExternalStore(appearance.subscribe, appearance.effective) === 'dark';
  const [expanded, setExpanded] = useState<Set<string>>(new Set());
  const snap = useSyncExternalStore(model.subscribe, model.get);
  const { select, setViewMode } = useHostCtx();
  // Laid out again only when the rows or what is folded changed; each row
  // below is drawn again only when what it shows changed.
  const { live, visible } = useMemo(() => {
    const live = model.pendingQuestions(items);
    const liveIDs = new Set(live.map(i => i.id));
    return { live, visible: items.filter(i => i.kind.t !== 'todo' && !liveIDs.has(i.id)) };
  }, [model, items]);
  const layout = useMemo(() => layoutRows(visible, expanded), [visible, expanded]);
  const last = layout.rows[layout.rows.length - 1];
  const liveRun = working && last?.t === 'activity' ? last.id : null;
  const toggle = useCallback((id: string) => setExpanded(s => { const n = new Set(s); n.has(id) ? n.delete(id) : n.add(id); return n; }), []);
  void select; void setViewMode;
  const headers = useMemo(() => conv && !conv.filtered ? threadHeaders(conv.c, layout.rows) : null, [conv, layout]);
  const markers = useMemo(() => indicators ? timeMarkers(layout.rows) : new Map<string, TimeMarker>(), [indicators, layout]);
  const newRow = indicators && newSince != null ? firstNewRow(layout.rows, newSince) : undefined;
  const rowView = (r: Row): React.ReactNode => {
    if (r.t === 'activity') return <ActivityRow key={r.id} items={r.items} live={r.id === liveRun} />;
    if (r.t === 'changes') return <ChangesRow key={r.id} changes={r.changes} sessionID={model['sessionID']} />;
    const k = r.item.kind;
    if (conv && k.t === 'userText') {
      const notice = switchboardStrip(k.text);
      if (notice != null) {
        const t = conv.c.threads.find(x => x.id === conv.c.threadsOf.get(r.item.id)?.[0]);
        return <SwitchboardNoticeLine key={r.id} text={notice} thread={t} time={r.item.timestamp} dark={dark} onPick={onPick} />;
      }
    }
    const long = layout.longs.get(r.item.id);
    const imgs = k.t === 'userText' ? dropImagePaths(k.text).map(p => snap.images[p]).filter(Boolean) : [];
    return <ItemRow key={r.id} item={r.item} copy={long?.whole ?? layout.replies.get(r.item.id)} long={long} images={imgs} onToggle={toggle} />;
  };
  return (
    <>
      {layout.rows.map(r => {
        const hdr = headers?.get(r.id);
        const threads = hdr && conv ? hdr.map(k => conv.c.threads.find(t => t.id === k)).filter((t): t is SwitchboardThread => !!t) : [];
        const marker = markers.get(r.id);
        const isNew = r.id === newRow && newSince != null;
        if (!threads.length && !marker && !isNew) return rowView(r);
        return (
          <React.Fragment key={r.id}>
            {marker && <TimeMarkerRow marker={marker} />}
            {isNew && <NewDivider since={newSince!} />}
            {threads.length > 0 && <ThreadHeader threads={threads} dark={dark} onPick={onPick} />}
            {rowView(r)}
          </React.Fragment>
        );
      })}
      {live.length > 0 && (
        <QuestionBatchCard key={'q:' + roundKey(live.map(i => (i.kind as any).q))}
          questions={live.map(i => (i.kind as any).q)} onSubmit={keys => model.answerQuestions(keys)}
          allowsOther={takesWords(snap.agent)} />
      )}
    </>
  );
}

const sameList = <T,>(a: readonly T[] | undefined, b: readonly T[] | undefined) =>
  a === b || (!!a && !!b && a.length === b.length && a.every((x, i) => x === b[i]));
/** The same row: the same object, or (a long message's shortened copy, made
 *  again at each layout) the same id, time and content. */
const sameItem = (a: TranscriptItem, b: TranscriptItem) =>
  a === b || (a.id === b.id && a.timestamp === b.timestamp && equal(a.kind, b.kind));
const sameLong = (a?: LongMessage, b?: LongMessage) =>
  a === b || (!!a && !!b && a.itemID === b.itemID && a.whole === b.whole && a.total === b.total && a.expanded === b.expanded);

/** One message, drawn again only when it changed. */
const ItemRow = React.memo(function ItemRow({ item, copy, long, images, onToggle }: {
  item: TranscriptItem; copy?: string; long?: LongMessage; images: string[]; onToggle: (id: string) => void;
}) {
  return (
    <MessageChrome item={item} copy={copy}>
      <TranscriptItemView item={item} images={images} />
      {long && <LongMessageBar m={long} onToggle={() => onToggle(long.itemID)} />}
    </MessageChrome>
  );
}, (a, b) => sameItem(a.item, b.item) && a.copy === b.copy && sameLong(a.long, b.long) && sameList(a.images, b.images) && a.onToggle === b.onToggle);

const ActivityRow = React.memo(function ActivityRow({ items, live }: { items: TranscriptItem[]; live: boolean }) {
  return <ActivityGroupView items={items} live={live} />;
}, (a, b) => a.live === b.live && sameList(a.items, b.items));

const ChangesRow = React.memo(function ChangesRow({ changes, sessionID }: { changes: TurnChanges; sessionID: string }) {
  return <TurnChangesView changes={changes} onOpen={() => openSurface('review', { sessionID, files: changes.files, since: changes.since })} />;
}, (a, b) => a.sessionID === b.sessionID && equal(a.changes, b.changes));

/** One formatter for every message's time (toLocaleTimeString builds one a call). */
const messageTime = new Intl.DateTimeFormat([], { hour: 'numeric', minute: '2-digit' });

/** MessageChrome: on hover, the time and Copy. */
function MessageChrome({ item, copy, children }: { item: TranscriptItem; copy?: string; children: React.ReactNode }) {
  const [copied, setCopied] = useState(false);
  const k = item.kind;
  const text = copy ?? (k.t === 'userText' || k.t === 'assistantText' ? k.text : '');
  if (!(k.t === 'userText' || k.t === 'assistantText') || (k.t === 'userText' && isHostAside(k.text))) return <>{children}</>;
  return (
    <div className="chat-msg" data-ts={scrubDate(item)}>
      {children}
      <div className="chat-msg-tools">
        {item.timestamp != null && <span className="chat-msg-time">{messageTime.format(item.timestamp)}</span>}
        <button title={k.t === 'assistantText' ? 'Copy the whole reply as Markdown' : 'Copy'}
                onClick={() => { navigator.clipboard?.writeText(text); setCopied(true); setTimeout(() => setCopied(false), 1200); }}>
          <SF name={copied ? 'checkmark' : 'doc.on.doc'} size={11} />
        </button>
      </div>
    </div>
  );
}

// ── Composer ────────────────────────────────────────────────────────────

export function ChatComposer({ placeholder, text, setText, onSend, disabled, busy, working, onStop, accent, autofocus,
                               canSendEmpty, onKey, onFiles }: {
  placeholder: string; text: string; setText: (t: string) => void; onSend: () => void; disabled?: boolean; busy?: boolean;
  working?: boolean; onStop?: () => void; accent: string; autofocus?: boolean; canSendEmpty?: boolean;
  onKey?: (e: React.KeyboardEvent<HTMLTextAreaElement>) => boolean; onFiles?: (f: File[]) => void;
}) {
  const ta = useRef<HTMLTextAreaElement>(null);
  const [focused, setFocused] = useState(false);
  const sendable = !disabled && !busy && (canSendEmpty || !!text.trim());
  useLayoutEffect(() => {
    const el = ta.current; if (!el) return;
    el.style.height = '0px';
    const line = 13.5 * 1.2 + 3;
    el.style.height = Math.min(Math.max(23, el.scrollHeight), Math.round(line * 12)) + 'px';
  }, [text]);
  useEffect(() => {
    if (autofocus && !document.activeElement?.closest('input, textarea, [contenteditable]')) ta.current?.focus();
    // The focus ring follows the element even while the window is inactive.
    if (document.activeElement === ta.current) setFocused(true);
  }, [autofocus]);
  return (
    <div className={cx('chat-composer', focused && 'focused')} style={{ ['--composer-accent' as any]: accent }}
         onMouseDown={e => { if (e.target === e.currentTarget) { e.preventDefault(); ta.current?.focus(); } }}>
      <textarea ref={ta} className="chat-composer-text" value={text} placeholder={placeholder} disabled={disabled}
                rows={1} spellCheck autoFocus={autofocus}
                onFocus={() => setFocused(true)} onBlur={() => setFocused(false)}
                onChange={e => setText(e.target.value)}
                onPaste={e => {
                  const files = onFiles && pastedFiles(e.clipboardData);
                  if (files) { e.preventDefault(); onFiles!(files); }
                }}
                onKeyDown={e => {
                  if (onKey?.(e)) return;
                  if (e.key === 'Escape' && working && onStop) { e.preventDefault(); onStop(); return; }
                  if (e.key === 'Enter' && !e.shiftKey && !e.altKey && !composing(e)) {
                    e.preventDefault(); if (sendable) onSend();
                  } else if (e.key === 'Enter' && !composing(e) && isMod(e)) { e.preventDefault(); if (sendable) onSend(); }
                }} />
      <div className="chat-composer-foot">
        <span className="chat-composer-hint">{working ? '⎋ stop   ⏎ send   ⇧⏎ newline' : '⏎ send   ⇧⏎ newline'}</span>
        <span style={{ flex: 1 }} />
        {working ? (
          <button className="chat-composer-stop" onClick={onStop} title="Stop the agent (Esc)"><SF name="stop.fill" size={11} weight={700} /></button>
        ) : (
          <button className="chat-composer-send" disabled={!sendable} onClick={() => sendable && onSend()} title="Send (⏎)"
                  style={sendable ? { background: accent } : undefined}>
            {busy ? <Spinner size={14} /> : <SF name="arrow.up" size={12} weight={700} />}
          </button>
        )}
      </div>
    </div>
  );
}

/** SlashCommandPalette — commands, or sessions for "@". */
function Palette({ rows, highlighted, title, agent, prefix, onPick, onHover }: {
  rows: (SlashCommand & { tag?: string })[]; highlighted: number; title: string; agent: string; prefix: string;
  onPick: (c: SlashCommand) => void; onHover: (i: number) => void;
}) {
  const listRef = useRef<HTMLDivElement>(null);
  useEffect(() => { listRef.current?.children[highlighted]?.scrollIntoView({ block: 'nearest' }); }, [highlighted]);
  return (
    <div className="chat-palette">
      <div className="chat-palette-head">
        <span className="chat-palette-title">{title}</span>
        <span className="tertiary">·</span>
        <span className="secondary">{agent}</span>
        <span style={{ flex: 1 }} />
        <span className="tertiary chat-palette-count">{rows.length}</span>
      </div>
      <div className="chat-palette-list" ref={listRef} style={{ height: 36 * Math.min(7, Math.max(1, rows.length)) + 6 }}>
        {rows.map((c, i) => (
          <div key={c.source + ':' + c.name} className={cx('chat-palette-row', i === highlighted && 'on')}
               onMouseDown={e => { e.preventDefault(); onPick(c); }} onMouseEnter={() => onHover(i)}>
            <span className="mono chat-palette-name">{prefix}{c.name}</span>
            <span className="chat-palette-desc">{c.description}</span>
            {(c.tag || c.source !== 'builtIn') && <span className="chat-palette-tag">{c.tag ?? c.source}</span>}
          </div>
        ))}
      </div>
    </div>
  );
}

function AttachmentChips({ files, onRemove }: { files: File[]; onRemove: (i: number) => void }) {
  const urls = useMemo(() => files.map(f => f.type.startsWith('image/') ? URL.createObjectURL(f) : null), [files]);
  useEffect(() => () => urls.forEach(u => u && URL.revokeObjectURL(u)), [urls]);
  return (
    <div className="chat-attachments">
      {files.map((f, i) => (
        <div key={i} className="chat-attachment" title={f.name}>
          {urls[i] ? <img src={urls[i]!} alt="" /> : <span className="chat-attachment-ph"><SF name="doc" size={14} /></span>}
          <span className="chat-attachment-name">{f.name}</span>
          <button onClick={() => onRemove(i)} title="Remove"><SF name="xmark.circle.fill" size={13} /></button>
        </div>
      ))}
    </div>
  );
}

/** QueuedMessagesStrip: messages waiting for the agent, above the composer. */
function QueuedStrip({ rows, agent, accent, alwaysEditable, onEdit, onDelete }: {
  rows: QueuedRow[]; agent: string; accent: string; alwaysEditable: boolean; onEdit: (q: QueuedRow) => void; onDelete: (q: QueuedRow) => void;
}) {
  if (!rows.length) return null;
  return (
    <div className="chat-queue" style={{ ['--queue-accent' as any]: accent }}>
      {rows.map(q => {
        const st = queuedStatus(q, agent);
        return (
          <div key={q.id} className="chat-queue-row">
            <SF name={queuedIcon(q)} size={11} weight={600} color={q.failure ? 'var(--red)' : accent} className="chat-queue-icon" />
            <div className="chat-queue-words">
              <span className="chat-queue-text">{q.text}</span>
              <span className={cx('chat-queue-status', st.tone)}>{st.text}</span>
            </div>
            {offersEdit(q, alwaysEditable) && <button className="chat-queue-edit" onClick={() => onEdit(q)}>Edit</button>}
            {offersDelete(q, alwaysEditable) && (
              <button className="chat-queue-x" title="Don't send it" onClick={() => onDelete(q)}><SF name="xmark" size={12} weight={600} /></button>
            )}
          </div>
        );
      })}
    </div>
  );
}

/** The composer with its palettes, attachments and held-messages strip. */
const TERM_COMMAND: SlashCommand = { name: 'term', description: "Open a terminal here, in this session's folder", source: 'bromure', tag: 'Bromure' };

function ComposerArea({ model, session, accent, mode, placeholder: ph, restStatus, onSent }: {
  model: ChatModel; session: AgentSession; accent: string; mode: 'live' | 'rest'; placeholder?: string; restStatus?: string | null;
  /** You said something: the "While you were away" panel has done its job. */
  onSent?: () => void;
}) {
  const snap = useSyncExternalStore(model.subscribe, model.get);
  const { host } = useHostCtx();
  const sessions = useRemote(host, s => s.agentSessions) ?? [];
  const workspaces = useRemote(host, s => s.workspaces) ?? [];
  const { text, files, notice, setText, setFiles, setNotice } = useDraft(host.target.id + ':' + session.id);
  const [hi, setHi] = useState(0);
  // /term — a shell of its own in this session's folder (ScratchTerminalDrawer).
  const [termShown, setTermShown] = useState(false);
  const canTerm = mode === 'live';
  useEffect(() => {
    if (!canTerm) return;
    const on = (e: KeyboardEvent) => { if (e.ctrlKey && !e.metaKey && !e.altKey && e.key === '`') { e.preventDefault(); setTermShown(v => !v); } };
    window.addEventListener('keydown', on);
    return () => window.removeEventListener('keydown', on);
  }, [canTerm]);
  const palQuery = text.startsWith('/') && !text.includes(' ') && !text.includes('\n') ? text.slice(1) : null;
  const menQuery = palQuery == null ? mentionQuery(text) : null;
  const peers = useMemo(() => menQuery == null ? [] : matchMentions(menQuery,
    peerCandidates(sessions as any, session.id, id => workspaces.find(w => w.id === id)?.name ?? '')), [menQuery, sessions, workspaces, session.id]);
  const rows: (SlashCommand & { tag?: string })[] = palQuery != null && mode === 'live' ? matchCommands(palQuery, canTerm ? [TERM_COMMAND, ...snap.slash] : snap.slash)
    : menQuery != null ? peers.map(p => ({ name: p.nick, description: p.title + (p.workspace ? ' · ' + p.workspace : ''), source: 'builtIn' as const, tag: p.assigned ? undefined : 'new name' }))
    : [];
  useEffect(() => setHi(0), [palQuery, menQuery]);
  useEffect(() => {
    const on = (e: Event) => { const d = (e as CustomEvent).detail; if (d?.session === session.id) setFiles(x => [...x, ...d.files]); };
    const draft = (e: Event) => {
      const d = (e as CustomEvent).detail;
      if (d.session === session.id) setText(t => t ? t + '\n\n' + d.prompt : d.prompt);
    };
    window.addEventListener('bromure:mod-draft', draft);
    window.addEventListener('bromure:chat-drop', on);
    return () => { window.removeEventListener('bromure:chat-drop', on); window.removeEventListener('bromure:mod-draft', draft); };
  }, [session.id, mode]);
  const pick = (c: SlashCommand) => {
    if (menQuery != null) {
      const p = peers.find(x => x.nick === c.name);
      if (p && !p.assigned) sessionCommand(host, p.sessionID, 'nickname', { nickname: p.nick });
      setText(completeMention(text, c.name));
      return;
    }
    const t = '/' + c.name + (c.takesArgument ? ' ' : '');
    if (c.source === 'bromure' && c.name === 'term') { setText(''); setTermShown(true); return; }
    setText(t);
    if (!c.takesArgument) { send(t); }
  };
  const send = async (raw = text) => {
    onSent?.();
    if (mode === 'rest' && files.length) { await resumeWithFiles(raw.trim(), files); return; }
    if (mode === 'rest') {
      const t = raw.trim();
      if (!t) return;
      // Memory saver's wake: the message shows as sent, the boot stays out of sight.
      if (isQuiet(session)) { quietEcho.set(session.id, t); window.dispatchEvent(new CustomEvent('bromure:quiet-echo')); }
      // The composer stays usable meanwhile: a boot can take a minute.
      if (!await resumeWithFiles(t, [], () => {})) {
        if (quietEcho.get(session.id) === t) { quietEcho.delete(session.id); window.dispatchEvent(new CustomEvent('bromure:quiet-echo')); }
      }
      return;
    }
    const f = files;
    if (!f.length && canTerm && ['/term', '/terminal'].includes(raw.trim().toLowerCase())) { setText(''); setTermShown(true); return; }
    setText(''); setFiles([]); setNotice(null);
    const r = await model.send(raw, f);
    // A file couldn't be copied over: nothing was typed; the draft and its
    // files come back, saying which.
    // Stopped: they come back as they were, nothing said.
    if (typeof r === 'object') {
      setText(t => [raw, t].filter(Boolean).join('\n\n')); setFiles(x => [...f, ...x]);
      setNotice(r.stopped ? null : notStagedText(r.notStaged, r.reason));
    }
  };
  // A paused session's composer takes files too: they go with the resume.
  const [resuming, setResuming] = useState(false);
  const resumeWithFiles = (words: string, f: File[], onResuming: (on: boolean) => void = setResuming) => resumeFiles(words, f, {
    request: body => host.request<any>('POST', `/agent-sessions/${encodeURIComponent(session.id)}/resume`, body, { timeoutMs: 150_000, allowError: true }),
    setText, setFiles, setNotice, setResuming: onResuming, refreshSoon: () => host.refreshSoon(),
    // Files too large to ride with the resume are copied in first: only
    // into a workspace that's on.
    workspaceRunning: () => runState(workspaceFor(host.state, session.profileID), vmFor(host.state, session.profileID)) === 'running',
    stage: async fs => { const r = await model.stage(fs); return { ...r, stopped: !!r.stopped }; },
    unstage: paths => { for (const path of paths) void host.guestFileOp(session.profileID, { op: 'remove', path }, 3600, 'bulk').catch(() => {}); },
  });
  const onKey = (e: React.KeyboardEvent<HTMLTextAreaElement>) => {
    if (!rows.length) return false;
    if (e.key === 'ArrowDown') { e.preventDefault(); setHi(h => (h + 1) % rows.length); return true; }
    if (e.key === 'ArrowUp') { e.preventDefault(); setHi(h => (h - 1 + rows.length) % rows.length); return true; }
    if (!composing(e) && (e.key === 'Tab' || (e.key === 'Enter' && !e.shiftKey))) { e.preventDefault(); pick(rows[Math.min(hi, rows.length - 1)]); return true; }
    if (e.key === 'Escape') { e.preventDefault(); setText(menQuery != null ? text.slice(0, Math.max(text.lastIndexOf(' '), text.lastIndexOf('\n')) + 1) : ''); return true; }
    return false;
  };
  const live = mode === 'live';
  // A delivered row leaves the strip after 30 s, checked every 5 s.
  const [now, setNow] = useState(Date.now());
  const hasDelivered = snap.held.some(q => q.deliveredAt != null);
  useEffect(() => {
    if (!hasDelivered) return;
    const t = setInterval(() => { setNow(Date.now()); model.reconcileQueued(); }, 5000);
    return () => clearInterval(t);
  }, [hasDelivered, model]);
  const placeholder = ph ?? (live ? `Message ${snap.agentName}… (or drop files)` : `Message ${snap.agentName}…`);
  return (
    <>
      {rows.length > 0 && (
        <div className="chat-palette-wrap">
          <Palette rows={rows} highlighted={Math.min(hi, rows.length - 1)} prefix={menQuery != null ? '@' : '/'}
                   title={menQuery != null ? 'Sessions' : 'Commands'} agent={menQuery != null ? 'sessions you can ask' : snap.agentName}
                   onPick={pick} onHover={setHi} />
        </div>
      )}
      {termShown && canTerm && (
        <ScratchTerminalDrawer workspaceID={session.profileID} sessionKey={session.id} cwd={session.cwd ?? '~'}
                               maxHeight={Math.max(160, Math.round(window.innerHeight * 0.5))} accent={accent}
                               onHide={() => setTermShown(false)} onClose={() => setTermShown(false)} />
      )}
      <div className="chat-divider" />
      <QueuedStrip rows={shownQueued(snap.held, now)} agent={snap.agentName} accent={accent} alwaysEditable={!live}
                   onEdit={h => { setText(text ? h.text + '\n\n' + text : h.text); model.dropHeld(h.id); }}
                   onDelete={h => model.dropHeld(h.id)} />
      <div className="chat-bottom">
        {!live && restStatus && (
          <div className="chat-rest-line"><Spinner size={10} /><span>{restStatus}</span></div>
        )}
        {!live && !restStatus && !isQuiet(session) && (
          <div className="chat-rest-line">
            <SF name={isArchived(session) ? 'archivebox' : 'pause.circle'} size={11} color="var(--label-secondary)" />
            <span>{isArchived(session) ? 'Archived. Your next message brings it back and carries on from here.'
              : 'Paused. Your next message picks it up from here.'}</span>
          </div>
        )}
        {notice && (
          <div className="chat-composer-notice"><SF name="exclamationmark.triangle.fill" size={11} color="var(--orange)" /><span>{notice}</span></div>
        )}
        {snap.staging.length > 0 && <StagingChips jobs={snap.staging} onStop={() => model.stopStaging()} />}
        {files.length > 0 && <AttachmentChips files={files} onRemove={i => setFiles(fs => fs.filter((_, k) => k !== i))} />}
        <ChatComposer placeholder={placeholder} text={text} setText={setText} onSend={() => send()} accent={accent}
                      autofocus={live} busy={snap.sending || resuming} disabled={resuming} working={live && snap.working} onStop={() => model.interrupt()}
                      canSendEmpty={files.length > 0} onKey={onKey}
                      onFiles={fs => setFiles(x => [...x, ...fs])} />
      </div>
    </>
  );
}

// ── The chat ────────────────────────────────────────────────────────────

/** The live chat (BeautifiedSessionView) or a read-back with the rest
 *  footer (SessionRestView): same rows, same composer. */
export function ChatView({ dashboard, session, accent, mode, parts = 'all', placeholder, restStatus }: {
  dashboard?: string; session: AgentSession; accent: string; mode: 'live' | 'fixture' | 'rest'; parts?: 'all' | 'transcript' | 'composer'; placeholder?: string;
  /** Rest mode: a session on its way back (launching, or live with no tab yet) says so instead of "Paused". */
  restStatus?: string | null;
}) {
  const model = useChatModel(session.id, mode === 'live' ? 'live' : 'copy');
  const snap = useSyncExternalStore(model.subscribe, model.get);
  const { host } = useHostCtx();
  const readAsset = useMemo(() => (op: Record<string,unknown>) =>
    host.guestFileOp(session.profileID,op,60), [host,session.profileID]);
  const [dropping, setDropping] = useState(false);
  const tail = useTailFollow(snap.items.length + ':' + snap.working + ':' + (snap.items[snap.items.length - 1]?.id ?? ''));
  const scroller = tail.ref;
  const composerMode = mode === 'rest' ? 'rest' : 'live';
  const lastIsReply = snap.items[snap.items.length - 1]?.kind.t === 'assistantText';
  const lastIsActivity = snap.items.length > 0 && isActivity(snap.items[snap.items.length - 1]);
  const todo = [...snap.items].reverse().find(i => i.kind.t === 'todo');
  const empty = snap.items.length === 0;
  const [, bump] = useState(0);
  useEffect(() => {
    const on = () => bump(n => n + 1);
    window.addEventListener('bromure:quiet-echo', on);
    return () => window.removeEventListener('bromure:quiet-echo', on);
  }, []);
  const echo = mode === 'rest' && isQuiet(session) ? quietEcho.get(session.id) : undefined;
  const sb = useSwitchboard(session, snap.items);
  const [threadFilter, setThreadFilter] = useState<string | null>(null);
  const dark = useSyncExternalStore(appearance.subscribe, appearance.effective) === 'dark';
  const shownItems = sb.c ? itemsIn(sb.c, threadFilter) : snap.items;
  const conv = sb.c ? { c: sb.c, filtered: effectiveFilter(sb.c, threadFilter) != null } : null;
  // What's new on arriving (the panel), and where it begins (the divider,
  // which stays after the panel is put away). The live chat only.
  const indicators = mode !== 'rest' && parts !== 'composer';
  const [whileAway, setWhileAway] = useState<UnseenSummary | null>(null);
  const [newSince, setNewSince] = useState<number | null>(null);
  const arrival = useRef<ChatArrivalTracker | null>(null);
  const pinnedRef = useRef(tail.pinned);
  pinnedRef.current = tail.pinned;
  const itemsRef = useRef(snap.items);
  itemsRef.current = snap.items;
  const readyRef = useRef(false);
  readyRef.current = !snap.loading;
  useEffect(() => {
    if (!indicators || parts !== 'all') return;
    const tracker = arrival.current = new ChatArrivalTracker();
    const tick = () => {
      const found = tracker.tick(session.id, itemsRef.current, readyRef.current,
        document.visibilityState === 'visible' && document.hasFocus(), pinnedRef.current, seenStore);
      if (found) { setNewSince(found.since); setWhileAway(w => sameSummary(w, found) ? w : found); }
    };
    tick();
    const t = setInterval(tick, 1000);
    return () => clearInterval(t);
  }, [indicators, parts, session.id]);
  const scrub = useScrubLabel(scroller, tail.sticky, indicators);
  const away = usePresence(!!whileAway, 150);
  const lastAway = useRef<UnseenSummary | null>(null);
  if (whileAway) lastAway.current = whileAway;
  const jumpShown = usePresence(indicators && !tail.pinned && !empty, 180);
  const jumpToNew = (s: UnseenSummary) => {
    setWhileAway(null);
    // What's new may be outside the Switchboard thread on show.
    setThreadFilter(null);
    if (s.firstItemIndex == null) { tail.toTail(); return; }
    tail.release();
    requestAnimationFrame(() => scroller.current?.querySelector(`[data-anchor="${NEW_DIVIDER_ID}"]`)?.scrollIntoView({ block: 'start', behavior: 'smooth' }));
  };
  // The guest's liveness beat stopped: what's shown may be old.
  const frozen = useRemote(host, s => s.vms?.find(v => v.id === session.profileID)?.guestUnresponsive === true) ?? false;
  const wsName = useRemote(host, s => s.workspaces?.find(w => w.id === session.profileID)?.name) ?? 'workspace';
  const [chatOpen,setChatOpen] = useState(false);
  const [unread,setUnread] = useState(false);
  const wasWorking = useRef(false);
  const pending = !!dashboard && model.pendingQuestions(snap.items).length>0;
  const openChat = () => { setChatOpen(true); setUnread(false); };
  useEffect(()=>{
    if (dashboard && wasWorking.current && !snap.working && !chatOpen) setUnread(true);
    wasWorking.current=snap.working;
  },[dashboard,snap.working,chatOpen]);
  useEffect(()=>{ if (pending) openChat(); },[pending]);
  useEffect(()=>{
    if(!dashboard) return;
    const reveal=(event:Event)=>{
      if((event as CustomEvent).detail?.session===session.id) openChat();
    };
    window.addEventListener('bromure:mod-draft',reveal);
    window.addEventListener('bromure:chat-drop',reveal);
    return ()=>{
      window.removeEventListener('bromure:mod-draft',reveal);
      window.removeEventListener('bromure:chat-drop',reveal);
    };
  },[dashboard,session.id]);
  useLayoutEffect(()=>{
    if(!dashboard || !chatOpen) return;
    scroller.current?.closest('.dashboard-conversation')?.querySelector<HTMLTextAreaElement>('.chat-composer-text')?.focus({preventScroll:true});
    tail.sticky.current=true;
    if(scroller.current) scroller.current.scrollTop=scroller.current.scrollHeight;
    const escape=(e:KeyboardEvent)=>{if(!e.defaultPrevented && e.key==='Escape') setChatOpen(false);};
    window.addEventListener('keydown',escape);
    return ()=>window.removeEventListener('keydown',escape);
  },[dashboard,chatOpen]);
  const composer = (
    <ComposerArea model={model} session={session} accent={accent} mode={composerMode} placeholder={placeholder} restStatus={restStatus}
                  onSent={() => { setWhileAway(null); if (dashboard) { openChat(); tail.toTail(); } }} />
  );
  if (dashboard) return <div className="chat">
    <ModSession.Provider value={session.id}>
      <ModReader.Provider value={mode === 'live' ? readAsset : null}>
        <div className="dashboard-stage">
          <ModDashboard id={dashboard} items={snap.items} loading={snap.loading} working={snap.working}
            chatToggle={<button aria-expanded={chatOpen} className="btn small dashboard-chat-toggle" onClick={()=>chatOpen?setChatOpen(false):openChat()}>
              {(unread || pending) && !chatOpen && <span aria-label="New reply">● </span>}Chat
            </button>}
            earlier={snap.canLoadEarlier ? ()=>model.loadEarlier() : undefined}/>
          <section className="dashboard-conversation" aria-label="Session chat" hidden={!chatOpen}>
            <header>
              <strong>{snap.agentName}</strong>
              {snap.working && <Spinner size={14}/>}
              <button className="btn small" aria-label="Close chat" onClick={()=>setChatOpen(false)}>✕</button>
            </header>
            <div className="chat-scroll-wrap">
              <div className="chat-scroll" ref={scroller}>
                <div className="chat-column">
                  {chatOpen && <>
                    {snap.canLoadEarlier && <button className="chat-earlier" onClick={()=>model.loadEarlier()}>Load earlier conversation</button>}
                    <Rows items={snap.items} working={snap.working} model={model}/>
                    {echo && <TranscriptItemView item={{id:'quiet-echo',kind:{t:'userText',text:echo}}}/>}
                    {snap.working && !lastIsActivity && (lastIsReply ? <StreamingCaret/> : <ThinkingRow since={snap.workingSince}/>)}
                  </>}
                </div>
              </div>
              {!tail.pinned && <JumpToLatest onClick={()=>tail.toTail()}/>}
            </div>
            <div className="chat-composer-only">{composer}</div>
          </section>
        </div>
      </ModReader.Provider>
    </ModSession.Provider>
  </div>;
  if (parts === 'composer') return <div className="chat chat-composer-only">{composer}</div>;
  return (
    <div className={cx('chat', dropping && 'dropping')} ref={chatMonoTrack}
         onDragOver={e => { if (e.dataTransfer.types.includes('Files')) { e.preventDefault(); setDropping(true); } }}
         onDragLeave={e => { if (e.currentTarget === e.target) setDropping(false); }}
         onDrop={e => { e.preventDefault(); setDropping(false); const f = [...e.dataTransfer.files]; if (f.length) window.dispatchEvent(new CustomEvent('bromure:chat-drop', { detail: { session: session.id, files: f } })); }}>
      {sb.c && sb.c.threads.length > 0 && (
        <ThreadBar c={sb.c} filter={threadFilter} setFilter={setThreadFilter} waiting={sb.waiting} dark={dark} />
      )}
      <ModSession.Provider value={session.id}>
      <ModReader.Provider value={mode === 'fixture' ? null : readAsset}>
      <ModShelf key={session.id} items={shownItems}/>
      <div className="chat-scroll-wrap">
      <div className="chat-scroll" ref={scroller}>
        <div className={cx('chat-column', session.role === 'switchboard' && 'switchboard')}>
          {(snap.canLoadEarlier) && (
            <button className="chat-earlier" disabled={snap.loadingEarlier} onClick={() => model.loadEarlier()}>
              {snap.loadingEarlier ? <><Spinner size={12} /> Loading earlier conversation… ({mb(snap.heldBytes)} of {mb(snap.fileSize)})</>
                : <><SF name="arrow.up.circle" size={12} /> Load earlier conversation</>}
            </button>
          )}
          {empty && !snap.working ? (
            <div className="chat-empty">
              {snap.loadIssue ? (
                <>
                  <SF name={snap.loadIssue === 'failed' ? 'exclamationmark.triangle' : 'questionmark.folder'} size={22} color="var(--label-secondary)" />
                  <span>{snap.loadIssue === 'failed' ? "Couldn't load this conversation — the machine didn't answer in time." : "This session's conversation wasn't found on its machine."}</span>
                  <button className="btn small" onClick={() => model.retry()}>Retry</button>
                </>
              ) : snap.loading ? (
                <><Spinner size={18} /><span>{mode === 'rest' ? 'Reading the conversation…' : 'Loading transcript…'}</span></>
              ) : mode === 'rest' ? (
                (session.openingMessage as string) ? <TranscriptItemView item={{ id: 'open', kind: { t: 'userText', text: session.openingMessage as string } }} /> : null
              ) : (
                <><SF name="text.bubble" size={30} color="var(--label-tertiary)" /><span>{snap.agentName} is ready. Say what you need.</span></>
              )}
            </div>
          ) : (
            <>
              <Rows items={shownItems} working={snap.working} model={model} conv={conv} onPick={setThreadFilter}
                    indicators={indicators} newSince={newSince} />
              {echo && <TranscriptItemView item={{ id: 'quiet-echo', kind: { t: 'userText', text: echo } }} />}
              {snap.working && !lastIsActivity && (lastIsReply ? <StreamingCaret /> : <ThinkingRow since={snap.workingSince} />)}
            </>
          )}
        </div>
      </div>
      {indicators && (
        <div className={cx('chat-overlay-top', !away.mounted && 'no-away')}>
          {away.mounted && lastAway.current && (
            <div className={cx('chat-away-wrap', away.on && 'on')}>
              <WhileAwayPanel summary={lastAway.current} onJump={() => jumpToNew(lastAway.current!)} onDismiss={() => setWhileAway(null)} />
            </div>
          )}
          <ScrubLabel label={scrub} />
        </div>
      )}
      {frozen && mode !== 'rest' && (
        <div className="chat-frozen-wrap"><UnresponsiveBanner onForceReboot={() => workspaceActions(host).reboot(session.profileID, wsName, true)} /></div>
      )}
      {jumpShown.mounted && (
        <div className={cx('chat-jump-wrap', jumpShown.on && 'on')}><JumpToLatest onClick={() => tail.toTail()} /></div>
      )}
      </div>
      </ModReader.Provider>
      </ModSession.Provider>
      {todo && todo.kind.t === 'todo' && composerMode === 'live' && (
        <div className="chat-todo-pin"><TodoListView title={todo.kind.title} rows={todo.kind.rows} /></div>
      )}
      {/* The agents this one started, at work. */}
      {parts === 'all' && composerMode === 'live' && <SubagentsPanel model={model.subagents} since={lastPrompt(snap.items)} />}
      {parts === 'all' && composer}
    </div>
  );
}

const mb = (n: number) => n >= 1e6 ? (n / 1e6).toFixed(1) + ' MB' : Math.round(n / 1e3) + ' KB';


// ── Switchboard threads (SwitchboardThreads.swift) ──────────────────────

const Swatch = ({ t, dark }: { t: SwitchboardThread; dark: boolean }) =>
  <span className="sb-swatch" style={{ background: threadInk(t.hue, dark) }} />;

/** SwitchboardThreadHeader: where the conversation turns to a chain. */
function ThreadHeader({ threads, dark, onPick }: { threads: SwitchboardThread[]; dark: boolean; onPick?: (id: string) => void }) {
  return (
    <div className="sb-thead">
      {threads.map(t => (
        <button key={t.id} className="sb-thead-name" title="Show only this thread" onClick={() => onPick?.(t.id)}>
          <Swatch t={t} dark={dark} /><span style={{ color: threadInk(t.hue, dark) }}>{t.name}</span>
        </button>
      ))}
      <span className="sb-thead-rule" style={{ background: `color-mix(in srgb, ${threadInk(threads[0].hue, dark)} 30%, transparent)` }} />
    </div>
  );
}

/** SwitchboardNoticeLine: a host notice, one quiet line. */
function SwitchboardNoticeLine({ text, thread, time, dark, onPick }: {
  text: string; thread?: SwitchboardThread; time?: number; dark: boolean; onPick?: (id: string) => void;
}) {
  let rest = text;
  if (thread) for (const f of [`“${thread.name}” `, `${thread.name} `]) if (rest.startsWith(f)) { rest = rest.slice(f.length); break; }
  return (
    <div className="sb-notice" data-ts={time}>
      {thread && (
        <button className="sb-thead-name" title="Show only this thread" onClick={() => onPick?.(thread.id)}>
          <Swatch t={thread} dark={dark} /><span style={{ color: threadInk(thread.hue, dark) }}>{thread.name}</span>
        </button>
      )}
      <span className="sb-notice-text">{rest}</span>
      <span style={{ flex: 1 }} />
      {time != null && <span className="sb-notice-time">{new Date(time).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}</span>}
    </div>
  );
}

/** SwitchboardThreadBar: every chain, one click to read only it. */
/** SwiftUI gives a Text a whole number of points across: a chip's words
 *  take as much room here (keyed by their text, so a new one measures again). */
function wholePoints(el: HTMLElement | null) {
  if (!el) return;
  el.style.width = '';
  const w = el.getBoundingClientRect().width;
  if (w > 0) el.style.width = Math.ceil(w - 0.01) + 'px';
}

function ThreadBar({ c, filter, setFilter, waiting, dark }: {
  c: ThreadedConversation; filter: string | null; setFilter: (f: string | null) => void; waiting: Set<string>; dark: boolean;
}) {
  const eff = effectiveFilter(c, filter);
  const chip = (key: string, selected: boolean, label: string, onClick: () => void, t?: SwitchboardThread) => {
    const ink = t ? threadInk(t.hue, dark) : 'var(--label)';
    return (
      <button key={key} className={cx('sb-chip', selected && 'on')} onClick={onClick}
              style={selected ? { background: `color-mix(in srgb, ${ink} 14%, transparent)`, boxShadow: `inset 0 0 0 1px color-mix(in srgb, ${ink} 60%, transparent)` } : undefined}>
        {t && <Swatch t={t} dark={dark} />}
        <span key={'l' + label} ref={wholePoints}>{label}</span>
        {t && <span key={'c' + t.count} ref={wholePoints} className="sb-chip-count">{t.count}</span>}
        {t?.sessionID && waiting.has(t.sessionID) && <span style={{ color: 'var(--red)' }}>Needs you</span>}
      </button>
    );
  };
  return (
    <div className="sb-bar">
      {chip('all', eff == null, 'All', () => setFilter(null))}
      {c.threads.map(t => chip(t.id, filter === t.id, t.name, () => setFilter(filter === t.id ? null : t.id), t))}
    </div>
  );
}

/** The Switchboard's threading for a chat, or null for any other session. */
function useSwitchboard(session: AgentSession, items: TranscriptItem[]) {
  const { host } = useHostCtx();
  const sessions = useRemote(host, s => s.agentSessions);
  const isSB = session.role === 'switchboard';
  const aliasKey = isSB ? (sessions ?? []).map(s => `${s.id}|${s.nickname ?? ''}|${s.title}|${s.deletedAt ?? ''}`).join('\n') : '';
  const aliases = useMemo(() => isSB ? switchboardAliases(sessions ?? []) : [], [aliasKey]); // eslint-disable-line react-hooks/exhaustive-deps
  const c = useMemo(() => isSB ? analyzeSwitchboard(items, aliases) : null, [isSB, items, aliases]);
  const waiting = useMemo(() => new Set((sessions ?? []).filter(s => s.awaitingAnswer === true).map(s => s.id)), [sessions]);
  return { c, waiting };
}
