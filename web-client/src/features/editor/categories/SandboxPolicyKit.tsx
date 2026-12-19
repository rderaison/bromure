// Controls shared by the Security panes this file's owner ports (Sandbox
// Policy, Supply Chain, Prompt Injection, PII Protection): the native
// GroupBox, macOS 26 checkbox / radio / stepper / bordered menu picker,
// and SandboxPolicyCards.swift's PolicyCard / PolicyIcon / PolicyRow /
// PolicyStatus.

import React, { useLayoutEffect, useRef, useState } from 'react';
import { SF } from '../../../ui/icons';
import { Popover, cx } from '../../../ui/kit';
import { InfoTip } from '../ui';
import { MacCheck, Stepper as MacStepper } from './FoldersKit';
import './SandboxPolicy.css';

/** Toggle(...) default macOS style: a 16pt checkbox and its label. */
export function Check({ checked, onChange, disabled, children, title, className }: {
  checked: boolean; onChange: (v: boolean) => void; disabled?: boolean; children?: React.ReactNode; title?: string; className?: string;
}) {
  return (
    <MacCheck checked={checked} onChange={onChange} disabled={disabled} help={title} className={cx('sp-check', className)}>
      {children != null ? <span className="sp-check-label">{children}</span> : undefined}
    </MacCheck>
  );
}

/** Picker(.radioGroup). */
export function RadioGroup<T extends string>({ value, options, onChange, disabled }: {
  value: T; options: { value: T; label: React.ReactNode }[]; onChange: (v: T) => void; disabled?: boolean;
}) {
  return (
    <div className={cx('sp-radios', disabled && 'disabled')} role="radiogroup">
      {options.map(o => (
        <label key={o.value} className="edm-radio sp-radio">
          <input type="radio" checked={o.value === value} disabled={disabled} onChange={() => onChange(o.value)} />
          <span className="edm-radio-dot" aria-hidden />
          <span>{o.label}</span>
        </label>
      ))}
    </div>
  );
}

/** GroupBox label symbols drawn to the Mac's 1x render, in label coordinates
 *  (x from the icon's left, y from the label's top). `adv` is the symbol's
 *  advance plus the Label's spacing (where the title starts); `h` the label
 *  row's height (ladybug's antennae make that label 1pt taller). */
const GBOX_GLYPHS: Record<string, { adv: number; h: number; ty?: number; g: React.ReactNode }> = {
  calendar: { adv: 20, h: 16, g: (
    <g fill="currentColor">
      <path d="M2 2h7a2 2 0 0 1 2 2v6a2 2 0 0 1-2 2H2a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2Zm-1 2.6V10a1 1 0 0 0 1 1h7a1 1 0 0 0 1-1V4.6Z" />
      <g opacity=".3"><rect x="4" y="5" width="1" height="1.6" /><rect x="6" y="5" width="1" height="1.6" /><rect x="8" y="5" width="1" height="1.6" /></g>
      <g opacity=".45"><rect x="2" y="7" width="1" height="1" /><rect x="4" y="7" width="1" height="1" /><rect x="6" y="7" width="1" height="1" /><rect x="8" y="7" width="1" height="1" /></g>
      <g opacity=".55"><rect x="2" y="9" width="1" height="1" /><rect x="4" y="9" width="1" height="1" /><rect x="6" y="9" width="1" height="1" /></g>
    </g>) },
  ladybug: { adv: 21, h: 17, g: (
    <g fill="none" stroke="currentColor" strokeLinecap="round">
      <ellipse cx="6" cy="4.6" rx="2.3" ry="1.8" fill="currentColor" stroke="none" />
      <path d="M4.6 3.2 3.9 1.6M7.4 3.2l.7-1.6" strokeWidth=".9" />
      <ellipse cx="6" cy="9.3" rx="4.4" ry="4" strokeWidth="1" />
      <path d="M6 6.6v6.4" strokeWidth=".7" opacity=".45" />
      <path d="M1.6 5.6.8 4.9M10.4 5.6l.8-.7M.4 8.6h1.1M10.5 8.6h1.1M1.8 11.9l-.8.8M10.2 11.9l.8.8" strokeWidth=".9" />
      <g fill="currentColor" stroke="none"><circle cx="4.5" cy="7.5" r=".75" /><circle cx="7.5" cy="7.5" r=".75" /><circle cx="3.6" cy="9.6" r=".75" /><circle cx="8.4" cy="9.6" r=".75" /><circle cx="4.6" cy="11.5" r=".7" /><circle cx="7.4" cy="11.5" r=".7" /></g>
    </g>) },
  'checkmark.shield': { adv: 18, h: 16, g: (
    <g fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round">
      <path d="M4.5 2.4C3.4 2.4 1.7 3 .5 3.6V8c0 2.3 2 3.6 4 4.4 2-.8 4-2.1 4-4.4V3.6C7.3 3 5.6 2.4 4.5 2.4Z" strokeWidth=".95" />
      <path d="m2.7 7.1 1.2 1.7 2.3-3.4" strokeWidth=".95" />
    </g>) },
  scroll: { adv: 21, h: 16, g: (
    <g fill="none" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth=".9">
      <path d="M1.2 4.4A1.15 1.15 0 1 1 2.5 3.1V11c0 .9.5 1.5 1.3 1.5H10c.8 0 1.2-.6 1.2-1.4V10.1H4.6V11.6" />
      <path d="M1.2 2H9.2c.6 0 1 .4 1 1.1V9.9" />
      <path d="M4.5 4.6h3.6M4.5 6.6H6.4" strokeWidth=".75" opacity=".7" />
    </g>) },
  'person.crop.circle.badge.checkmark': { adv: 20, h: 16, ty: -2, g: (
    <g>
      <defs>
        <mask id="sp-gm-pcbc" maskUnits="userSpaceOnUse" x="-5" y="-2" width="20" height="18">
          <rect x="-5" y="-2" width="20" height="18" fill="#fff" />
          <circle cx="-.5" cy="9" r="3.7" fill="#000" />
        </mask>
        <mask id="sp-gm-pcbc-check" maskUnits="userSpaceOnUse" x="-5" y="-2" width="20" height="18">
          <rect x="-5" y="-2" width="20" height="18" fill="#fff" />
          <path d="m-1.8 9.1.9.9 1.6-1.9" fill="none" stroke="#000" strokeWidth=".95" strokeLinecap="round" strokeLinejoin="round" />
        </mask>
      </defs>
      <g mask="url(#sp-gm-pcbc)" fill="currentColor">
        <circle cx="4.5" cy="6.5" r="4.8" fill="none" stroke="currentColor" strokeWidth="1" />
        <circle cx="4.4" cy="5.1" r="1.55" />
        <path d="M1.7 10.4c.7-1.3 1.7-1.9 2.9-1.9s2.2.6 2.9 1.9c-.8.8-1.8 1.2-2.9 1.2s-2.1-.4-2.9-1.2Z" />
      </g>
      <circle cx="-.5" cy="9" r="2.7" fill="currentColor" mask="url(#sp-gm-pcbc-check)" />
    </g>) },
  'lock.fill': { adv: 19, h: 16, g: (
    <g fill="currentColor">
      <path d="M2.7 6V4.1a1.85 1.85 0 0 1 3.7 0V6" fill="none" stroke="currentColor" strokeWidth=".95" />
      <rect x="1" y="6" width="6.3" height="5.9" rx="1" />
    </g>) },
};

const WRAP_SLACK = 0;

/** GroupBox(label: Label(title, systemImage:)) { … .padding(8) }
 *  A GroupBox is as wide as its content: wrapped text reports its longest
 *  line, not the width it was offered. CSS can't shrink a box to its wrapped
 *  lines, so measure them once laid out at full width. A text field or a
 *  Divider (both flexible in SwiftUI) keeps the box full width. */
export function GBox({ icon, title, children, style }: { icon: string; title: React.ReactNode; children?: React.ReactNode; style?: React.CSSProperties }) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box) return;
    const fit = () => {
      box.style.width = '';
      if (box.querySelector('input[type=text], input[type=password], input:not([type]), textarea, .sp-hdivider, .sp-fill')) return;
      const r = box.getBoundingClientRect();
      const cs = getComputedStyle(box);
      let right = r.left + parseFloat(cs.paddingLeft);
      const walk = document.createTreeWalker(box, NodeFilter.SHOW_TEXT);
      const range = document.createRange();
      for (let n = walk.nextNode(); n; n = walk.nextNode()) {
        if (!n.textContent?.trim()) continue;
        range.selectNodeContents(n);
        for (const lr of range.getClientRects()) if (lr.width) right = Math.max(right, lr.right);
      }
      box.querySelectorAll('svg, button, .sp-menu, .edm-check-box').forEach(e => {
        const er = e.getBoundingClientRect();
        if (er.width) right = Math.max(right, er.right);
      });
      // The right padding carries WRAP_SLACK: CoreText sets a line ~1pt wider than
      // Chromium, so text that just fits here wraps on the Mac.
      const w = Math.ceil(right - r.left + parseFloat(cs.paddingRight) - WRAP_SLACK);
      if (w < r.width) box.style.width = `${w}px`;
    };
    fit();
    const ro = new ResizeObserver(fit);
    if (box.parentElement) ro.observe(box.parentElement);
    return () => ro.disconnect();
  });
  return (
    <div className="sp-gbox-wrap">
      {GBOX_GLYPHS[icon] ? (
        <div className={cx('sp-gbox-label', 'drawn')} style={{ height: GBOX_GLYPHS[icon].h }}>
          <span className="sp-gbox-icon" style={{ width: GBOX_GLYPHS[icon].adv }}>
            <svg viewBox={`0 0 13 ${GBOX_GLYPHS[icon].h}`} width="13" height={GBOX_GLYPHS[icon].h} aria-hidden>{GBOX_GLYPHS[icon].g}</svg>
          </span>
          <span style={GBOX_GLYPHS[icon].ty != null ? { top: GBOX_GLYPHS[icon].ty } : undefined}>{title}</span>
        </div>
      ) : <div className="sp-gbox-label"><SF name={icon} size={13} /><span>{title}</span></div>}
      <div className="sp-gbox" ref={ref} style={style}>{children}</div>
    </div>
  );
}

/** Stepper(value:in:) with its label. */
export function Stepper({ value, min, max, onChange, disabled, children }: {
  value: number; min: number; max: number; onChange: (v: number) => void; disabled?: boolean; children?: React.ReactNode;
}) {
  return (
    <span className={cx('sp-stepper-wrap', disabled && 'disabled')}>
      <span className="sp-stepper-label">{children}</span>
      <MacStepper value={value} min={min} max={max} disabled={disabled} onChange={onChange} />
    </span>
  );
}

/** A Picker(.menu) drawn as macOS's bordered pop-up button (filled capsule). */
export function MenuPicker<T extends string>({ value, options, onChange, disabled, width, className, ariaLabel }: {
  value: T; options: { value: T; label: string; disabled?: boolean }[]; onChange: (v: T) => void; disabled?: boolean;
  width?: number; className?: string; ariaLabel?: string;
}) {
  const cur = options.find(o => o.value === value);
  return (
    <span className={cx('sp-menu', disabled && 'disabled', className)} style={{ width }}>
      {/* NSPopUpButton sizes to its widest item: every label sits in one grid cell. */}
      <span className="sp-menu-label">
        {options.map(o => <span key={o.value} style={{ visibility: o.value === value ? 'visible' : 'hidden' }}>{o.label}</span>)}
        {!cur && <span>{value}</span>}
      </span>
      {/* NSPopUpButton's up/down chevrons, drawn to the 1x render (7×10). */}
      <svg className="sp-menu-chev" viewBox="0 0 7 10" width="7" height="10" aria-hidden><path d="M.6 3.4 3.5.6l2.9 2.8M.6 6.6l2.9 2.8 2.9-2.8" /></svg>
      <select value={value} disabled={disabled} aria-label={ariaLabel} onChange={e => onChange(e.target.value as T)}>
        {options.map(o => <option key={o.value} value={o.value} disabled={o.disabled}>{o.label}</option>)}
      </select>
    </span>
  );
}

/** Segmented Picker (macOS 26 look: grey track, raised selected segment). */
export function Segmented<T extends string>({ value, options, onChange, ariaLabel }: {
  value: T; options: { value: T; label: string; disabled?: boolean }[]; onChange: (v: T) => void; ariaLabel?: string;
}) {
  return (
    <div className="sp-seg" role="radiogroup" aria-label={ariaLabel}>
      {options.map(o => (
        <button key={o.value} disabled={o.disabled} className={cx(o.value === value && 'on')} onClick={() => onChange(o.value)}>{o.label}</button>
      ))}
    </div>
  );
}

/** A small bordered button (.buttonStyle(.bordered).controlSize(.small)). */
export function SmallButton({ icon, children, onClick, disabled, prominent }: {
  icon?: string; children?: React.ReactNode; onClick?: () => void; disabled?: boolean; prominent?: boolean;
}) {
  return (
    <button className={cx('sp-smallbtn', prominent && 'prominent')} disabled={disabled} onClick={onClick}>
      {icon && <SF name={icon} size={12} />}{children}
    </button>
  );
}

/** A borderless (link-coloured) button with an optional symbol. */
export function PlainButton({ icon, children, onClick, disabled, title, destructive }: {
  icon?: string; children?: React.ReactNode; onClick?: () => void; disabled?: boolean; title?: string; destructive?: boolean;
}) {
  return (
    <button className={cx('sp-plainbtn', destructive && 'destructive')} disabled={disabled} onClick={onClick} title={title} aria-label={title}>
      {icon && <SF name={icon} size={13} />}{children}
    </button>
  );
}

/** allowlistEditor(title:list:) — one entry per row, ⊖ to remove, "Add entry". */
export function Allowlist({ title, list, onChange }: { title: string; list: string[]; onChange: (l: string[]) => void }) {
  return (
    <div className="sp-allow">
      <div className="sp-allow-title">{title}</div>
      {list.map((v, i) => (
        <div key={i} className="sp-allow-row">
          <input className="field sp-field" spellCheck={false} value={v}
                 onChange={e => { const c = [...list]; c[i] = e.target.value; onChange(c); }} />
          <button className="sp-allow-del" aria-label="Remove" onClick={() => { const c = [...list]; c.splice(i, 1); onChange(c); }}>
            <SF name="minus.circle.fill" size={14} />
          </button>
        </div>
      ))}
      <div>
        {/* Button { Label("Add entry", systemImage: "plus.circle") }.buttonStyle(.bordered).controlSize(.small) */}
        <button className="sp-smallbtn sp-addentry" onClick={() => onChange([...list, ''])}>
          <svg viewBox="0 0 11 11" width="11" height="11" aria-hidden><circle cx="5.5" cy="5.5" r="4.95" /><path d="M5.5 3v5M3 5.5h5" /></svg>
          Add entry
        </button>
      </div>
    </div>
  );
}

// ── SandboxPolicyCards.swift ────────────────────────────────────────────

const TINT: Record<string, [string, string]> = {
  red: ['#ff6a6d', '#f2302f'], teal: ['#43d3dd', '#00b1bd'], indigo: ['#8478ff', '#5a4ee5'],
  purple: ['#d555e5', '#b42ec7'], gray: ['#b0b0b4', '#8c8c91'], orange: ['#ffa755', '#f48423'],
};

/** A white SF Symbol on a tinted rounded square. */
export function PolicyIcon({ symbol, tint, size = 22 }: { symbol: string; tint: keyof typeof TINT | string; size?: number }) {
  const [a, b] = TINT[tint] ?? [tint, tint];
  return (
    <span className="sp-picon" style={{ width: size, height: size, borderRadius: size * 0.27, background: `linear-gradient(${a}, ${b})` }}>
      <SF name={symbol} size={Math.round(size * 0.55)} weight={600} color="#fff" />
    </span>
  );
}

/** Settings grouped in a rounded card, title row with icon / ⓘ / accessory. */
export function PolicyCard({ title, icon, tint = 'red', info, accessory, children }: {
  title?: React.ReactNode; icon?: string; tint?: string; info?: string; accessory?: React.ReactNode; children?: React.ReactNode;
}) {
  return (
    <div className="sp-card">
      {title != null && (
        <div className="sp-card-head">
          {icon && <PolicyIcon symbol={icon} tint={tint} />}
          <span className="sp-card-title">{title}</span>
          {info && <InfoTip text={info} />}
          <span style={{ flex: 1 }} />
          {accessory}
        </div>
      )}
      {children}
    </div>
  );
}

/** One setting: name + caption on the left, its control on the right. */
export function PolicyRow({ title, caption, info, children }: {
  title: React.ReactNode; caption?: React.ReactNode; info?: string; children?: React.ReactNode;
}) {
  return (
    <div className="sp-prow">
      <div className="sp-prow-text">
        <div className="sp-prow-title">{title}{info && <InfoTip text={info} />}</div>
        {caption && <div className="sp-caption">{caption}</div>}
      </div>
      {children}
    </div>
  );
}

export type Tone = 'ok' | 'warn' | 'bad' | 'neutral';
/** A short status line: a colored dot and the text. */
export function PolicyStatus({ text, tone = 'neutral' }: { text: string; tone?: Tone }) {
  return (
    <div className={cx('sp-status', tone)}>
      <span className="sp-status-dot" /><span className="sp-status-text">{text}</span>
    </div>
  );
}

/** An orange/red/green Label(text, systemImage:) in caption size. */
export function StatusLabel({ icon, text, color }: { icon: string; text: string; color: string }) {
  return <div className="sp-statuslabel" style={{ color }}><SF name={icon} size={11} /><span>{text}</span></div>;
}

/** A borderless icon Menu (the firewall rule's clock). */
export function IconMenu({ icon, color, items, title }: {
  icon: string; color?: string; title?: string; items: ({ label: string; action: () => void } | 'divider')[];
}) {
  const [at, setAt] = useState<DOMRect | null>(null);
  return (
    <>
      <button className="sp-iconmenu" title={title} aria-label={title} style={{ color }}
              onClick={e => setAt((e.currentTarget as HTMLElement).getBoundingClientRect())}>
        <SF name={icon} size={13} />
      </button>
      {at && (
        <Popover anchor={at} onClose={() => setAt(null)}>
          <div className="sp-menulist">
            {items.map((it, i) => it === 'divider' ? <div key={i} className="menu-sep" /> : (
              <div key={i} className="menu-item" onMouseUp={() => { setAt(null); it.action(); }}>{it.label}</div>
            ))}
          </div>
        </Popover>
      )}
    </>
  );
}

/** confirmationDialog — an alert-style sheet over the editor. */
export function Confirm({ title, message, confirm, onConfirm, onCancel }: {
  title: string; message: string; confirm: string; onConfirm: () => void; onCancel: () => void;
}) {
  return (
    <div className="sp-confirm-backdrop" onMouseDown={e => { if (e.target === e.currentTarget) onCancel(); }}>
      <div className="sp-confirm" role="alertdialog">
        <div className="sp-confirm-title">{title}</div>
        <div className="sp-confirm-msg">{message}</div>
        <button className="btn destructive" onClick={onConfirm}>{confirm}</button>
        <button className="btn" autoFocus onClick={onCancel}>Cancel</button>
      </div>
    </div>
  );
}
