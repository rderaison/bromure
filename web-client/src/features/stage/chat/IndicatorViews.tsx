// TranscriptIndicators.swift views: TranscriptTimeMarkerRow,
// TranscriptNewDivider, WhileAwayPanel, ScrubLabelView, JumpToLatestButton —
// Bromure's BrandInk look (flat, square, hairlines, tracked uppercase labels).

import React, { useEffect, useRef, useState } from 'react';
import { SF } from '../../../ui/icons';
import { cx } from '../../../ui/kit';
import { dayLabel, timeLabel, unseenCounts, WHILE_AWAY_SHOWN_MS, type TimeMarker, type UnseenSummary } from './indicators';

/** Keeps a view mounted through its exit transition: `shown` flips `on`
 *  a frame after mounting (enter) and unmounts `ms` after it goes false. */
export function usePresence(shown: boolean, ms: number): { mounted: boolean; on: boolean } {
  const [mounted, setMounted] = useState(shown);
  const [on, setOn] = useState(false);
  useEffect(() => {
    if (shown) {
      setMounted(true);
      const r = requestAnimationFrame(() => requestAnimationFrame(() => setOn(true)));
      return () => cancelAnimationFrame(r);
    }
    setOn(false);
    const t = setTimeout(() => setMounted(false), ms);
    return () => clearTimeout(t);
  }, [shown, ms]);
  return { mounted, on };
}

/** A day or a long pause, across the column. */
export function TimeMarkerRow({ marker }: { marker: TimeMarker }) {
  return (
    <div className={cx('chat-tmark', marker.kind)}>
      {marker.kind === 'day'
        ? <span className="chat-brand-label s11 chat-tmark-day">{dayLabel(marker.date)}</span>
        : <span className="chat-brand-label chat-tmark-time">{timeLabel(marker.date)}</span>}
      <span className="chat-tmark-rule" />
    </div>
  );
}

/** Where the new part of the conversation begins. */
export const NEW_DIVIDER_ID = 'chat-new-divider';
export function NewDivider({ since }: { since: number }) {
  return (
    <div className="chat-newdiv" data-anchor={NEW_DIVIDER_ID}>
      <span className="chat-newdiv-bar" />
      <span className="chat-brand-label s11 chat-newdiv-new">New</span>
      <span className="chat-brand-label chat-newdiv-since">Since {timeLabel(since)}</span>
      <span className="chat-newdiv-rule" />
    </div>
  );
}

/** Floats over the chat on arriving: what happened, and the way to it.
 *  Goes by itself after a few seconds, not while the pointer is on it. */
export function WhileAwayPanel({ summary, onJump, onDismiss }: { summary: UnseenSummary; onJump: () => void; onDismiss: () => void }) {
  const hovering = useRef(false);
  useEffect(() => {
    let t: ReturnType<typeof setTimeout>;
    const wait = (ms: number) => { t = setTimeout(() => (hovering.current ? wait(250) : onDismiss()), ms); };
    wait(WHILE_AWAY_SHOWN_MS);
    return () => clearTimeout(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [summary]);
  return (
    <div className="chat-away" onMouseEnter={() => { hovering.current = true; }} onMouseLeave={() => { hovering.current = false; }}>
      <span className="chat-away-bar" />
      <div className="chat-away-head chat-brand-label">
        <span className="chat-away-title">While you were away</span>
        <span className="chat-away-counts">{unseenCounts(summary)}</span>
        <span style={{ flex: 1, minWidth: 8 }} />
        <button className="chat-away-x" title="Dismiss" aria-label="Dismiss" onClick={onDismiss}><SF name="xmark" size={14} weight={600} /></button>
      </div>
      <div className="chat-away-body">
        {summary.latest ? <span className="chat-away-latest">{summary.latest}</span> : <span style={{ flex: 1 }} />}
        <button className="chat-brand-chip prominent" onClick={onJump}>Read what's new</button>
      </div>
    </div>
  );
}

/** The floating label while scrolling back. */
export function ScrubLabel({ label }: { label: string | null }) {
  const last = useRef(label);
  if (label) last.current = label;
  return <div className={cx('chat-scrub chat-brand-label s11', label && 'on')} aria-hidden>{label ?? last.current}</div>;
}

/** GuestUnresponsiveBanner: over a chat whose guest has gone silent. */
export function UnresponsiveBanner({ onForceReboot }: { onForceReboot: () => void }) {
  return (
    <div className="chat-frozen">
      <SF name="exclamationmark.triangle.fill" size={13} color="var(--orange)" />
      <div className="chat-frozen-words">
        <span className="chat-frozen-title">This workspace isn't responding</span>
        <span className="chat-frozen-sub">It may be out of memory. What's shown here may be out of date.</span>
      </div>
      <span style={{ flex: 1, minWidth: 8 }} />
      <button className="btn small" onClick={onForceReboot}>Force Reboot</button>
    </div>
  );
}

/** Back to the end of the chat, when scrolled up. */
export function JumpToLatest({ onClick }: { onClick: () => void }) {
  return (
    <button className="chat-brand-chip" onClick={onClick}>
      <SF name="arrow.down" size={12} weight={700} />
      <span>Jump to latest</span>
    </button>
  );
}
