// MarkdownBlocks (CodingKanbanView.swift): the Mac's small block renderer
// the inbox letter uses — headings, bullets, fenced code, paragraphs, with
// inline bold / italic / `code` per line. Its metrics differ from the
// chat's markdown (12 pt body, 7 pt between blocks), so it's ported as is.

import React from 'react';
import { renderInline } from '../stage/chat/Markdown';

type Block =
  | { t: 'heading'; level: number; text: string }
  | { t: 'bullet'; items: string[] }
  | { t: 'code'; lines: string[] }
  | { t: 'paragraph'; text: string };

export function markdownBlocks(text: string): Block[] {
  const out: Block[] = [];
  let bullets: string[] = [], code: string[] = [], paragraph: string[] = [];
  let inCode = false;
  const flushBullets = () => { if (bullets.length) { out.push({ t: 'bullet', items: bullets }); bullets = []; } };
  const flushParagraph = () => { if (paragraph.length) { out.push({ t: 'paragraph', text: paragraph.join(' ') }); paragraph = []; } };
  for (const line of text.split('\n')) {
    const trimmed = line.trim();
    if (trimmed.startsWith('```')) {
      if (inCode) { out.push({ t: 'code', lines: code }); code = []; } else { flushBullets(); flushParagraph(); }
      inCode = !inCode;
      continue;
    }
    if (inCode) { code.push(line); continue; }
    if (!trimmed) { flushBullets(); flushParagraph(); continue; }
    if (trimmed.startsWith('#')) {
      flushBullets(); flushParagraph();
      const level = /^#+/.exec(trimmed)![0].length;
      out.push({ t: 'heading', level: Math.min(level, 3), text: trimmed.replace(/^#+/, '').trim() });
      continue;
    }
    if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) { flushParagraph(); bullets.push(trimmed.slice(2)); continue; }
    flushBullets();
    paragraph.push(trimmed);
  }
  if (inCode && code.length) out.push({ t: 'code', lines: code });
  flushBullets();
  flushParagraph();
  return out;
}

export function MarkdownBlocks({ text, compact = false }: { text: string; compact?: boolean }) {
  const body = compact ? 11 : 12, codeSize = compact ? 10 : 11;
  const heading = (l: number) => l === 1 ? (compact ? 12.5 : 15) : l === 2 ? (compact ? 12 : 13.5) : (compact ? 11.5 : 12.5);
  return (
    <div className="ib-mdb selectable" style={{ gap: compact ? 3 : 7 }}>
      {markdownBlocks(text).map((b, i) => {
        switch (b.t) {
          case 'heading':
            return <div key={i} style={{ fontSize: heading(b.level), fontWeight: 700, paddingTop: compact ? 0 : 2 }}>{renderInline(b.text)}</div>;
          case 'bullet':
            return (
              <div key={i} className="ib-mdb-bullets">
                {b.items.map((it, j) => (
                  <div key={j} className="ib-mdb-bullet" style={{ fontSize: body }}><span>•</span><span>{renderInline(it)}</span></div>
                ))}
              </div>
            );
          case 'code':
            return <pre key={i} className="ib-mdb-code" style={{ fontSize: codeSize }}>{b.lines.join('\n')}</pre>;
          case 'paragraph':
            return <div key={i} style={{ fontSize: body }}>{renderInline(b.text)}</div>;
        }
      })}
    </div>
  );
}
