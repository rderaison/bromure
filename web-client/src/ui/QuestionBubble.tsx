import React, { useId } from 'react';

/** SF "questionmark.bubble.fill" as the Mac draws it (at 11 pt: a 12 × 9.6
 *  rounded bubble, its tail low on the left, the "?" cut out so what's
 *  behind shows through, not white). Lucide's stand-in was an outline whose
 *  fill took the text colour, hiding the "?". `size`: the symbol's point
 *  size; `color`: its colour (else the text's). */
export function QuestionBubble({ size = 11, color, style }: { size?: number; color?: string; style?: React.CSSProperties }) {
  const id = 'qb' + useId().replace(/:/g, '');
  const w = 12 * size / 11;
  return (
    <svg width={w} height={w} viewBox="0 0 12 12" aria-hidden
         style={{ flexShrink: 0, color, verticalAlign: 'middle', ...style }}>
      <mask id={id}>
        <rect width="12" height="12" fill="#fff" />
        <g transform="translate(6 4.8) scale(.82) translate(-6 -4.8)">
          <path d="M4.35 3.85c0-.95.72-1.6 1.68-1.6.95 0 1.65.6 1.65 1.42 0 .66-.38.98-.9 1.33-.44.3-.72.58-.72 1.2v.2" fill="none" stroke="#000" strokeWidth="1.2" strokeLinecap="round" />
          <circle cx="6.05" cy="7.75" r=".68" fill="#000" />
        </g>
      </mask>
      <g mask={`url(#${id})`} fill="currentColor">
        <rect x="0" y="0" width="12" height="9.6" rx="2.5" />
        <path d="M2.6 9.2 L2.85 11.35 Q2.95 11.95 3.45 11.55 L6.3 9.2 Z" />
      </g>
    </svg>
  );
}
