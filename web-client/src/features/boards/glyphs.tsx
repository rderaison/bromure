// SF Symbols the boards draw where Lucide's twin inks a different shape or
// size, as inline SVG measured against the Mac render (`bromure-ac
// __shot-ui hub-…`). Each box is the symbol's ink plus SF's side bearings.

import React from 'react';

type G = { size?: number; color?: string; style?: React.CSSProperties };
const box = (w: number, h: number, size: number | undefined, style?: React.CSSProperties) =>
  ({ width: size ?? w, height: (size ?? w) * h / w, viewBox: `0 0 ${w} ${h}`, style: { flexShrink: 0, display: 'block', ...style }, 'aria-hidden': true });

/** `plus` — two strokes, square caps rounded. */
export function PlusGlyph({ size = 11, color = 'currentColor', weight = 1.6, style }: G & { weight?: number }) {
  return <svg {...box(11, 11, size, style)} fill="none" stroke={color} strokeWidth={weight} strokeLinecap="round"><path d="M5.5 0.8v9.4M0.8 5.5h9.4" /></svg>;
}

/** `play.fill` — a solid triangle with softened corners. */
export function PlayFillGlyph({ size = 7.5, color = 'currentColor', style }: G) {
  return <svg {...box(7.5, 8, size, style)}><path d="M0.9 0.6Q0.4 0.3 0.4 0.9V7.1Q0.4 7.7 0.9 7.4L7 4.4Q7.4 4 7 3.6Z" fill={color} /></svg>;
}

/** `chevron.down` at a small control's menu indicator: thin, wide. */
export function ChevronDownGlyph({ size = 7.5, color = 'currentColor', weight = 1.3, style }: G & { weight?: number }) {
  return <svg {...box(7.5, 4.5, size, style)} fill="none" stroke={color} strokeWidth={weight} strokeLinecap="round" strokeLinejoin="round"><path d="M0.7 0.7L3.75 3.8 6.8 0.7" /></svg>;
}

/** `wrench.and.screwdriver` — a wrench and a screwdriver crossed. */
export function WrenchScrewdriverGlyph({ size = 13, color = 'currentColor', style }: G) {
  return (
    <svg {...box(13, 13, size, style)} fill="none" stroke={color} strokeWidth={1.15} strokeLinecap="round" strokeLinejoin="round">
      {/* screwdriver: tip top-left, handle bottom-right */}
      <path d="M1 1.2l1.5-.4 4.2 4.2-1.1 1.1L1.4 2z" />
      <path d="M6.9 6.9l1-1 4 4a1.1 1.1 0 0 1 0 1.5l-.5.5a1.1 1.1 0 0 1-1.5 0l-4-4 1-1" />
      {/* wrench: jaw top-right, handle bottom-left */}
      <path d="M9.6 1.1a2.6 2.6 0 0 0-2.3 3.5L1.6 10.3a1.1 1.1 0 0 0 1.6 1.6l5.7-5.7a2.6 2.6 0 0 0 3.5-2.3l-1.5 1.2-1.6-.5-.5-1.6z" />
    </svg>
  );
}

/** `arrow.triangle.branch` — a stem that forks up into two arrows. */
export function BranchGlyph({ size = 16, color = 'currentColor', style }: G) {
  return (
    <svg {...box(16, 16, size, style)} fill="none" stroke={color} strokeWidth={1.7} strokeLinecap="round" strokeLinejoin="round">
      <path d="M8 15V9.5Q8 7.8 6.6 6.6L2.6 2.9M8 9.5Q8 7.8 9.4 6.6l4-3.7" />
      <path d="M2.2 6.2V2.4h3.8M13.8 6.2V2.4H10" />
    </svg>
  );
}

/** `switch.2` — two toggles: the top one outlined with its knob left, the
 *  bottom one solid with its knob (cut out) right. */
export function Switch2Glyph({ size = 15, color = 'currentColor', style }: G) {
  const id = React.useId();
  return (
    <svg {...box(15, 15, size, style)}>
      <mask id={id}><rect width="15" height="15" fill="#fff" /><circle cx="11.2" cy="11.6" r="2.1" fill="#000" /></mask>
      <rect x="0.75" y="0.75" width="13.5" height="5.9" rx="2.95" fill="none" stroke={color} strokeWidth={1.5} />
      <circle cx="3.8" cy="3.7" r="1.9" fill={color} />
      <rect x="0" y="8.2" width="15" height="6.8" rx="3.4" fill={color} mask={`url(#${id})`} />
    </svg>
  );
}

/** `person.crop.circle.fill` — a disc with the person cut out. */
export function PersonCircleFillGlyph({ size = 16, color = 'currentColor', style }: G) {
  const id = React.useId();
  return (
    <svg {...box(16, 16, size, style)}>
      <mask id={id}><rect width="16" height="16" fill="#fff" />
        <circle cx="8" cy="6.1" r="2.7" fill="#000" />
        <path d="M3.3 12.6Q4.6 9.9 8 9.9t4.7 2.7Q11 14.4 8 14.4t-4.7-1.8z" fill="#000" /></mask>
      <circle cx="8" cy="8" r="7.4" fill={color} mask={`url(#${id})`} />
    </svg>
  );
}

/** `square.grid.2x2.fill` — four rounded tiles. */
export function Grid2x2FillGlyph({ size = 16, color = 'currentColor', style }: G) {
  return (
    <svg {...box(16, 16, size, style)} fill={color}>
      <rect x="1" y="1" width="6.2" height="6.2" rx="1.6" /><rect x="8.8" y="1" width="6.2" height="6.2" rx="1.6" />
      <rect x="1" y="8.8" width="6.2" height="6.2" rx="1.6" /><rect x="8.8" y="8.8" width="6.2" height="6.2" rx="1.6" />
    </svg>
  );
}

/** `circle` at 14 pt: a 13 pt ring. */
export function RingGlyph({ size = 14, color = 'currentColor', style }: G) {
  return <svg {...box(14, 14, size, style)} fill="none" stroke={color} strokeWidth={1.1}><circle cx="7" cy="7" r="6.2" /></svg>;
}

/** `paperplane.fill` — a solid dart pointing up-right, notched at the tail. */
export function PaperplaneFillGlyph({ size = 11.5, color = 'currentColor', style }: G) {
  return <svg {...box(12, 12, size, style)}><path d="M11.4 0.6Q11.7 0.9 11.5 1.3L7.4 11.2Q7.1 11.8 6.6 11.2L5.2 6.8 0.8 5.4Q0.2 5 0.8 4.6L10.7 0.5Q11.1 0.3 11.4 0.6Z" fill={color} /></svg>;
}

/** `chevron.up.chevron.down` — a pop-up button's indicator. */
export function UpDownGlyph({ size = 7.5, color = 'currentColor', weight = 1.5, style }: G & { weight?: number }) {
  return <svg {...box(7.5, 12, size, style)} fill="none" stroke={color} strokeWidth={weight} strokeLinecap="round" strokeLinejoin="round"><path d="M0.8 4.2L3.75 0.9 6.7 4.2M0.8 7.8L3.75 11.1 6.7 7.8" /></svg>;
}
