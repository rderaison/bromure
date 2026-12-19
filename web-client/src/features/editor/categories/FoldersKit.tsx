// Controls the Machine panes (Folders, Environment, MCP, Browser, Resources)
// and Appearance share: macOS 26 checkbox Toggle, list-row cards, the
// borderless "+ Add…" button, Stepper, Slider, radio group, color well,
// bordered pop-up, and the text-prompt alert. Styles in Folders.css (.edm-).

import React, { useState } from 'react';
import { Button, Sheet, cx } from '../../../ui/kit';
import { SF } from '../../../ui/icons';
import './Folders.css';

/** Toggle(isOn:) { Label(title, systemImage:) } — macOS 26 checkbox. */
export function MacCheck({ checked, onChange, disabled, children, help, className }: {
  checked: boolean; onChange: (v: boolean) => void; disabled?: boolean; children?: React.ReactNode; help?: string; className?: string;
}) {
  return (
    <label className={cx('edm-check', disabled && 'disabled', className)} title={help}>
      <input type="checkbox" checked={checked} disabled={disabled} onChange={e => onChange(e.target.checked)} />
      <span className="edm-check-box" aria-hidden><svg viewBox="0 0 16 16" width="16" height="16"><path d="M4 8.4 6.9 11.2 12.2 4.8" /></svg></span>
      {children !== undefined && <span className="edm-check-label">{children}</span>}
    </label>
  );
}

/** Label(title, systemImage:) — glyph + title, at .subheadline.weight(.semibold).
 *  The glyphs the Browser pane uses are drawn to SF's measured ink (box,
 *  offset in the 16pt checkbox row) and the title starts where the Mac's
 *  does: a Label's icon column is as wide as the symbol's own advance. */
const LABEL_GLYPHS: Record<string, { adv: number; x: number; y: number; w: number; h: number; d: React.ReactNode }> = {
  globe: { adv: 21, x: 0, y: 3, w: 11, h: 11, d: (
    <g fill="none" stroke="currentColor" strokeWidth="1.1">
      <circle cx="5.5" cy="5.5" r="4.95" /><ellipse cx="5.5" cy="5.5" rx="2.2" ry="4.95" />
      <path d="M5.5.6v9.8M.6 5.5h9.8M1.4 3.1h8.2M1.4 7.9h8.2" />
    </g>) },
  'person.badge.key.fill': { adv: 19, x: 0, y: 3, w: 12, h: 11, d: (
    <g fill="currentColor">
      <circle cx="4.6" cy="2.6" r="2.4" />
      <path d="M0 10.2c0-2.6 2-4.2 4.6-4.2 1.4 0 2.6.4 3.5 1.2V11H.8c-.5 0-.8-.3-.8-.8z" />
      <circle cx="10.2" cy="6.3" r="1.8" /><rect x="9.55" y="7.4" width="1.3" height="3.6" rx=".4" />
    </g>) },
  'arrow.up.doc.fill': { adv: 19, x: 0, y: 2, w: 10, h: 12, d: (
    <g><path fill="currentColor" d="M1.6 0h4.3L10 4.1v6.3c0 .9-.7 1.6-1.6 1.6H1.6C.7 12 0 11.3 0 10.4V1.6C0 .7.7 0 1.6 0z" />
      <path fill="var(--ed-window-bg, #fff)" opacity=".45" d="M5.6.4v3.1c0 .5.4.9.9.9h3.1z" />
      <path fill="none" stroke="var(--ed-window-bg, #fff)" strokeWidth="1.2" strokeLinecap="round" strokeLinejoin="round" d="M5 10V6.4M3.4 7.9 5 6.3l1.6 1.6" /></g>) },
  'arrow.down.doc.fill': { adv: 19, x: 0, y: 2, w: 10, h: 12, d: (
    <g><path fill="currentColor" d="M1.6 0h4.3L10 4.1v6.3c0 .9-.7 1.6-1.6 1.6H1.6C.7 12 0 11.3 0 10.4V1.6C0 .7.7 0 1.6 0z" />
      <path fill="var(--ed-window-bg, #fff)" opacity=".45" d="M5.6.4v3.1c0 .5.4.9.9.9h3.1z" />
      <path fill="none" stroke="var(--ed-window-bg, #fff)" strokeWidth="1.2" strokeLinecap="round" strokeLinejoin="round" d="M5 6.2v3.6M3.4 8.3 5 9.9l1.6-1.6" /></g>) },
  'video.fill': { adv: 24, x: 1, y: 4, w: 14, h: 9, d: (
    <g fill="currentColor"><rect width="9.6" height="9" rx="2" /><path d="M10.6 3.3 13.2.9c.3-.3.8-.1.8.3v6.6c0 .4-.5.6-.8.3l-2.6-2.4z" /></g>) },
  'mic.fill': { adv: 20, x: 1, y: 2, w: 9, h: 12, d: (
    <g><rect x="2.6" y="0" width="3.8" height="8" rx="1.9" fill="currentColor" />
      <path fill="none" stroke="currentColor" strokeWidth="1.1" strokeLinecap="round" d="M.7 5.3c0 2.2 1.7 3.9 3.8 3.9s3.8-1.7 3.8-3.9M4.5 9.2v2.3M2.4 11.45h4.2" /></g>) },
};
export function SymLabel({ symbol, children, className }: { symbol: string; children: React.ReactNode; className?: string }) {
  const g = LABEL_GLYPHS[symbol];
  if (!g) return <span className={cx('edm-symlabel', className)}><SF name={symbol} size={14} weight={500} /><span>{children}</span></span>;
  return (
    <span className={cx('edm-symlabel drawn', className)}>
      <span className="edm-symlabel-icon" style={{ width: g.adv }}>
        <svg width={g.w} height={g.h} viewBox={`0 0 ${g.w} ${g.h}`} style={{ left: g.x, top: g.y }} aria-hidden>{g.d}</svg>
      </span>
      <span>{children}</span>
    </span>
  );
}

/** A list row on `platformTextBackground`, 8pt padding, radius 6. */
export function RowCard({ children, style, className }: { children: React.ReactNode; style?: React.CSSProperties; className?: string }) {
  return <div className={cx('edm-card', className)} style={style}>{children}</div>;
}

/** Button { Label("…", systemImage: "plus") }.buttonStyle(.borderless) */
export function BorderlessButton({ symbol, children, onClick, disabled, help, className }: {
  symbol?: string; children?: React.ReactNode; onClick?: () => void; disabled?: boolean; help?: string; className?: string;
}) {
  return (
    <button className={cx('edm-borderless', className)} onClick={onClick} disabled={disabled} title={help} aria-label={help}>
      {symbol && <SF name={symbol} size={children ? 15 : 14} />}{children && <span>{children}</span>}
    </button>
  );
}

/** The minus-circle remove button. */
export const RemoveButton = ({ onClick, help }: { onClick: () => void; help?: string }) =>
  <BorderlessButton symbol="minus.circle" onClick={onClick} help={help} className="edm-remove" />;

/** Stepper — the up/down capsule. */
export function Stepper({ value, onChange, min, max, step = 1, disabled }: {
  value: number; onChange: (v: number) => void; min: number; max: number; step?: number; disabled?: boolean;
}) {
  const clamp = (v: number) => Math.min(max, Math.max(min, v));
  return (
    <span className={cx('edm-stepper', disabled && 'disabled')} role="spinbutton" aria-valuenow={value} aria-valuemin={min} aria-valuemax={max}
          tabIndex={0} onKeyDown={e => {
            if (e.key === 'ArrowUp') { e.preventDefault(); onChange(clamp(value + step)); }
            if (e.key === 'ArrowDown') { e.preventDefault(); onChange(clamp(value - step)); }
          }}>
      <button tabIndex={-1} disabled={disabled || value >= max} onClick={() => onChange(clamp(value + step))} aria-label="Increment">
        <svg viewBox="0 0 20 13" width="20" height="13"><path d="M4.5 8.9 10 3.7l5.5 5.2" /></svg>
      </button>
      <button tabIndex={-1} disabled={disabled || value <= min} onClick={() => onChange(clamp(value - step))} aria-label="Decrement">
        <svg viewBox="0 0 20 13" width="20" height="13"><path d="M4.5 4.1 10 9.3l5.5-5.2" /></svg>
      </button>
    </span>
  );
}

/** Slider(value:in:) — the macOS 26 track and its 20×16 capsule knob. */
export function Slider({ value, onChange, min, max, step = 0.01, style }: {
  value: number; onChange: (v: number) => void; min: number; max: number; step?: number; style?: React.CSSProperties;
}) {
  const pct = ((value - min) / (max - min)) * 100;
  return (
    <input type="range" className="edm-slider" min={min} max={max} step={step} value={value} style={{ ...style, ['--pct' as any]: `${pct}%` }}
           onChange={e => onChange(Number(e.target.value))} />
  );
}

/** Picker(.radioGroup) */
export function RadioGroup<T extends string>({ value, options, onChange }: {
  value: T; options: { value: T; label: string }[]; onChange: (v: T) => void;
}) {
  return (
    <div className="edm-radios" role="radiogroup">
      {options.map(o => (
        <label key={o.value} className="edm-radio">
          <input type="radio" checked={value === o.value} onChange={() => onChange(o.value)} />
          <span className="edm-radio-dot" aria-hidden />
          <span>{o.label}</span>
        </label>
      ))}
    </div>
  );
}

/** ColorPicker(supportsOpacity: false) — the capsule color well. */
export function ColorWell({ value, onChange, label }: { value: string; onChange: (hex: string) => void; label: string }) {
  return (
    <label className="edm-colorrow">
      <span>{label}</span>
      <span className="edm-colorwell">
        <span className="edm-colorwell-fill" style={{ background: value }} />
        <input type="color" value={normalizeHex(value)} aria-label={label} onChange={e => onChange(e.target.value.toUpperCase())} />
      </span>
    </label>
  );
}

export function normalizeHex(h: string): string {
  let s = (h || '').trim().replace(/^#/, '');
  if (s.length === 3) s = s.split('').map(c => c + c).join('');
  return /^[0-9a-f]{6}$/i.test(s) ? `#${s.toLowerCase()}` : '#000000';
}

/** Picker(.menu) bordered (a Form-less Picker): grey rounded box + ⌃⌄. */
export function BorderedPopUp<T extends string>({ value, options, onChange, style }: {
  value: T; options: { value: T; label: string }[]; onChange: (v: T) => void; style?: React.CSSProperties;
}) {
  const cur = options.find(o => o.value === value);
  return (
    <span className="edm-popup" style={style}>
      <span className="edm-popup-label">
        {/* NSPopUpButton sizes to its widest item */}
        {options.map(o => <span key={o.value} className="edm-popup-sizer" aria-hidden>{o.label}</span>)}
        <span className="edm-popup-cur">{cur?.label ?? value}</span>
      </span>
      <svg className="edm-popup-chev" viewBox="0 0 10 14" width="10" height="14" aria-hidden><path d="M1.6 5 5 1.7 8.4 5M1.6 9 5 12.3 8.4 9" /></svg>
      <select value={value} onChange={e => onChange(e.target.value as T)}>
        {options.map(o => <option key={o.value} value={o.value}>{o.label}</option>)}
      </select>
    </span>
  );
}

/** An NSAlert-style prompt with one text field (iOS "Add a shared folder"). */
export function TextPrompt({ title, message, placeholder, okLabel = 'Add', onOK, onCancel }: {
  title: string; message?: string; placeholder?: string; okLabel?: string; onOK: (v: string) => void; onCancel: () => void;
}) {
  const [v, setV] = useState('');
  return (
    <Sheet width={300} onClose={onCancel}>
      <form className="edm-prompt" onSubmit={e => { e.preventDefault(); onOK(v); }}>
        <div className="edm-prompt-title">{title}</div>
        {message && <div className="edm-prompt-msg">{message}</div>}
        <input className="field" autoFocus spellCheck={false} autoComplete="off" value={v} placeholder={placeholder}
               onChange={e => setV(e.target.value)} onKeyDown={e => { if (e.key === 'Escape') { e.stopPropagation(); onCancel(); } }} />
        <div className="edm-prompt-buttons">
          <Button type="submit" variant="prominent">{okLabel}</Button>
          <Button type="button" onClick={onCancel}>Cancel</Button>
        </div>
      </form>
    </Sheet>
  );
}

/** "2 minutes ago" — RelativeDateTimeFormatter(.full). */
export function relativeAge(d: Date): string {
  const s = (d.getTime() - Date.now()) / 1000;
  const rtf = new Intl.RelativeTimeFormat('en', { numeric: 'auto' });
  const units: [Intl.RelativeTimeFormatUnit, number][] = [['year', 31536000], ['month', 2592000], ['week', 604800], ['day', 86400], ['hour', 3600], ['minute', 60], ['second', 1]];
  for (const [u, n] of units) if (Math.abs(s) >= n || u === 'second') return rtf.format(Math.round(s / n), u);
  return '';
}
