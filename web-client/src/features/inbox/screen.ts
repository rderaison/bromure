// What an agent's terminal screen says, read from its text — a port of
// AgentScreen.swift (shapes + AgentPhrases) and TerminalScreens.swift
// (TerminalPrompt / SessionFailure / TerminalScan) for the decisions inbox:
// a dialog on screen becomes an "Approval" message, answered with the keys
// the Mac would press. Keep it in step with the Swift; the tests pin the
// shapes the Mac's own tests pin.

import { bromureBlockHeadline, bromureBlockOf, type BromureBlock } from '../stage/transcript/parse';
import type { TranscriptItem } from '../stage/transcript/types';

/** One selectable row of a dialog the agent put up ("1. Yes, proceed"). */
export interface LoginOption { index: number; label: string; detail?: string }

const isLetter = (c: string) => /\p{L}/u.test(c);
const isNumber = (c: string) => /\p{N}/u.test(c);
const isLower = (c: string) => /\p{Ll}/u.test(c);
const hasLetter = (s: string) => /\p{L}/u.test(s);
const chars = (s: string) => Array.from(s);
/** Swift's `trimmingCharacters(in: .whitespaces)`. */
const trimWS = (s: string) => s.replace(/^[\s ]+|[\s ]+$/gu, '');
const isSpaceOrNbsp = (c: string | undefined) => c === ' ' || c === ' ';
/** Drop leading characters while `pred` holds. */
function dropWhile(s: string, pred: (c: string) => boolean): string {
  const a = chars(s);
  let i = 0;
  while (i < a.length && pred(a[i])) i++;
  return a.slice(i).join('');
}
function prefixWhile(s: string, pred: (c: string) => boolean): string {
  const a = chars(s);
  let i = 0;
  while (i < a.length && pred(a[i])) i++;
  return a.slice(0, i).join('');
}
const count = (s: string) => chars(s).length;
const first = (s: string) => chars(s)[0];
const last = (s: string) => { const a = chars(s); return a[a.length - 1]; };
const dropFirst = (s: string, n = 1) => chars(s).slice(n).join('');

// ── AgentPhrases ────────────────────────────────────────────────────────

export type Topic = 'login' | 'trust' | 'permission' | 'auth' | 'quota' | 'generic' | 'footer' | 'questionFooter';

const TABLE: Record<string, Partial<Record<Topic, string[]>>> = {
  '*': {
    auth: [
      'api key is invalid', 'invalid api key', 'invalid x-api-key', 'incorrect api key',
      'api key not valid', "didn't provide an api key", 'invalid_api_key',
      'x-api-key header is invalid', 'invalid access token', 'authentication_error',
      'authentication error', 'authentication failed', 'invalid authentication',
      '401 unauthorized', 'not authenticated', 'invalid bearer token',
      'could not refresh token', 'permission_error', 'login expired', 'session expired',
      'token has expired', 'token expired', 'oauth token', 'sign in again', 're-authenticate',
      'subscription has expired', 'subscription is invalid', 'subscription expired',
      'requires login', 'requires you to log in', 'run login', 'authentication required',
      'no api key', 'missing api key', 'run `/login`', 'please run /login', 'please log in',
      'not logged in',
    ],
    quota: [
      'credit balance is too low', 'usage limit reached', 'reached your usage limit',
      "you've reached your usage", 'hit your limit', 'hit your usage limit',
      'insufficient_quota', 'rate_limit', 'rate-limit', 'rate limit reached',
      'rate limit exceeded', 'rate limited', 'being rate limit', 'quota exceeded',
      'exceeded your current quota', 'overloaded_error', 'session limit reached',
      'out of credits', 'too many requests', 'monthly spend limit',
    ],
    footer: [
      '↑/↓', '↑↓', 'enter to select', 'enter to confirm', 'esc to cancel', 'esc to close',
      'esc to exit', 'esc close', 'press enter to continue', 'press enter to confirm',
      'enter to submit', 'esc to go back', '↵ confirm', 'enter select', 'enter confirm',
      'up/down navigate', 'ctrl+c:cancel',
    ],
    questionFooter: ['enter to select', 'space to toggle'],
  },
  claude: {
    login: ['select login method', "browser didn't open", 'paste code here',
      'not logged in', 'please run /login', 'run /login'],
    auth: ['please run /login', 'not logged in', 'please log in'],
    trust: ['yes, i trust this folder', 'quick safety check', 'trust the files in this',
      'is this a project you created'],
    permission: ['do you want to proceed', 'do you want to make this edit', 'do you want to create',
      'do you want to allow', 'requires confirmation', "don't ask again"],
  },
  codex: {
    login: ['sign in with chatgpt', 'sign in with your chatgpt', 'sign in with device code',
      'provide your own api key', 'finish signing in via your browser',
      'paste or type your api key'],
    auth: ['could not be refreshed', 'please log out and sign in again', 'auth error code'],
    trust: ['do you trust the contents of this directory', 'allow codex to work in this folder',
      'you are running codex in'],
    permission: ['would you like to run the following command', 'would you like to make the following edits',
      'would you like to grant', "don't ask again"],
  },
  kimi: {
    login: ['kimi login', 'llm not set', 'run /login or /provider', 'sign in to kimi code',
      'oauth login expired', 'login required'],
    auth: ['provider.auth_error', 'authorization failed', 'llm not set', 'oauth login expired'],
    quota: ['provider.rate_limit', 'insufficient balance'],
    generic: ['no model configured', 'failed to run prompt'],
    trust: ['trust this folder?', "don't trust"],
    permission: ['run this command?', 'write this file?', 'apply these edits?', 'approve once',
      'approve for this session'],
  },
  grok: {
    login: ['grok login', 'approve in your browser', 'to sign in, open this url', 'not signed in'],
    auth: ['run /login to re-authenticate', 'authentication rejected', 'not signed in'],
    quota: ['hit your weekly limit', 'hit your free usage limit'],
    trust: ['do you trust the contents of this directory', 'enter or y to trust',
      'grok build may run or modify contents'],
    permission: ['yes, proceed', 'no, reject', "don't ask again"],
    footer: ['enter or y to trust'],
  },
  muse: {
    login: ['log in with browser', 'open this page to sign in'],
    trust: ['do you trust this workspace?', 'trust and continue'],
    permission: ['would you like to run the following command', 'allow this stage once'],
  },
  omp: {
    login: ['set up your providers', 'select provider to login', 'paste the authorization code',
      'no models available', 'no api key', 'api key is not set', 'missing api key',
      'anthropic_api_key', 'no model selected'],
    auth: ['no api key found', 'missing api key'],
    permission: ['allow tool:'],
  },
};

export function phrases(topic: Topic, agent?: string | null): string[] {
  const out = [...(TABLE['*'][topic] ?? [])];
  if (agent && TABLE[agent]) out.push(...(TABLE[agent][topic] ?? []));
  else if (agent == null) for (const [k, t] of Object.entries(TABLE)) if (k !== '*') out.push(...(t[topic] ?? []));
  return out;
}

/** Lowercased, curly quotes straightened, runs of spaces folded. */
export function normalize(s: string): string {
  let t = s.toLowerCase();
  for (const [f, to] of [['’', "'"], ['‘', "'"], ['“', '"'], ['”', '"'], [' ', ' ']] as const) t = t.split(f).join(to);
  return t.split(' ').filter(Boolean).join(' ');
}

export function matches(text: string, topic: Topic, agent?: string | null): boolean {
  const t = normalize(text);
  return phrases(topic, agent).some(p => t.includes(p));
}

const EVERYDAY_LOGIN = new Set([
  'not logged in', 'please run /login', 'run /login', 'please log in', 'not signed in',
  'login required', 'llm not set', 'run /login or /provider', 'kimi login', 'grok login',
  'oauth login expired', 'no models available', 'no api key', 'api key is not set',
  'missing api key', 'anthropic_api_key', 'no model selected',
]);

// ── AgentScreen: shapes ────────────────────────────────────────────────

export interface Menu { options: LoginOption[]; selected?: number; firstOffset: number; lastOffset: number; numbered: boolean }
export interface Checklist {
  options: LoginOption[]; checked: boolean[]; cursor?: number; submitLabel?: string;
  firstOffset: number; lastOffset: number;
}

/** Claude ❯, Codex ›, Kimi ▶/❯, omp ❯, others ➤ ►. */
const CURSOR_GLYPHS = ['❯', '›', '▶', '➤', '►', '→'];

/** A line without the dialog box drawn around it ("│ ❯ 1. Yes   │"). */
export function unboxed(line: string): string {
  let s = line;
  const inner = dropWhile(s, c => c === ' ');
  const c0 = first(inner);
  if (c0 !== undefined && '│┃|'.includes(c0)) {
    s = dropFirst(inner);
    if (first(s) === ' ') s = dropFirst(s);
  }
  let a = chars(s);
  while (a.length && ' │┃|'.includes(a[a.length - 1])) a = a.slice(0, -1);
  return a.join('');
}

/** A box's top or bottom edge, or a rule across the screen. */
export function isRule(line: string): boolean {
  const t = trimWS(line);
  return t !== '' && chars(t).every(c => '─━═╭╮╰╯┌┐└┘╌┄'.includes(c));
}

export function isBoxEdge(line: string): boolean {
  const t = trimWS(line);
  const c = first(t);
  return c !== undefined && '╭┌├╞'.includes(c) && t.includes('──');
}

function glyphRow(line: string): boolean {
  const t = trimWS(unboxed(line));
  const g = first(t);
  if (g === undefined || !CURSOR_GLYPHS.includes(g)) return false;
  return count(t) === 1 || isSpaceOrNbsp(chars(t)[1]);
}

export function isKeyHintLine(line: string): boolean {
  const t = trimWS(line);
  if (!t) return false;
  if (matches(t, 'footer', null)) return true;
  const low = t.toLowerCase();
  if (/(ctrl|tab|esc|enter|shift|space|alt)\s*[+:]/.test(low)) return true;
  if (/^[0-9]+\/[0-9]+\s*:/.test(low)) return true;
  if (/^[←↑↓⇅⇄]/u.test(t) || /^[←→↑↓]\s*\/?\s*[←→↑↓]/u.test(t)) return true;
  const a = chars(t);
  const inner = a.slice(1, -1).join('');
  return inner.includes('│') && t.includes(':');
}

export function isSelectionHint(line: string): boolean {
  const low = line.toLowerCase();
  if (!isKeyHintLine(line)) return false;
  return /[0-9]+\/[0-9]+\s*:/.test(low) || low.includes('select') || low.includes('next option') || low.includes('to move');
}

export function isStatusChrome(line: string): boolean {
  const t = trimWS(unboxed(line));
  if (!t) return false;
  const low = t.toLowerCase();
  if (low === '[stop]' || low.endsWith(' [stop]') || low.includes('esc to interrupt')
    || low.includes('esc to cancel') || low.includes('ctrl+c to interrupt')) return true;
  if (/[↓↑]\s?[0-9][0-9.,]*\s?[kKmM]?(\s+tokens)?\s*\)?$/u.test(t)) return true;
  const g = first(t)!;
  if (!/\p{Alphabetic}/u.test(g) && !/[0-9]/.test(g) && !'[("\'`/~.-'.includes(g)
    && /\s[0-9]+(m\s?[0-9]+)?s$/.test(t)) return true;
  return false;
}

export function deglyphed(t: string): string {
  const g = first(t);
  if (g === undefined || !CURSOR_GLYPHS.includes(g) || !isSpaceOrNbsp(chars(t)[1])) return t;
  return dropWhile(dropFirst(t), c => isSpaceOrNbsp(c));
}

export function optionMarkerStripped(label: string): string {
  const m = first(label);
  if (m === undefined || !'○◉●◯◎'.includes(m) || !isSpaceOrNbsp(chars(label)[1])) return label;
  return trimWS(dropFirst(label, 2));
}

interface NumberedRow { index: number; label: string; cursor: boolean }

/** "❯ 1. Yes", "› 2. No (esc)", "1) Yes", Grok's "1 (●) Yes, proceed". */
function numberedRow(line: string): NumberedRow | null {
  const s = trimWS(unboxed(line));
  let cursor = false;
  let body = s;
  const g = first(body);
  if (g !== undefined && (CURSOR_GLYPHS.includes(g) || g === '>')) {
    cursor = true;
    body = dropWhile(dropFirst(body), c => isSpaceOrNbsp(c));
  }
  const bracketed = first(body) === '[';
  if (bracketed) body = dropFirst(body);
  const digits = prefixWhile(body, isNumber);
  const n = /^[0-9]+$/.test(digits) ? parseInt(digits, 10) : NaN;
  if (!(n >= 1 && n <= 9)) return null;
  let rest = dropFirst(body, count(digits));
  if (bracketed) {
    if (first(rest) !== ']') return null;
    rest = dropFirst(rest);
  } else if (first(rest) === '.' || first(rest) === ')') {
    rest = dropFirst(rest);
  } else if (rest.startsWith(' (●)') || rest.startsWith(' (◉)')) {
    cursor = true; rest = dropFirst(rest, 4);
  } else if (rest.startsWith(' (○)') || rest.startsWith(' ( )')) {
    rest = dropFirst(rest, 4);
  } else {
    return null;
  }
  if (first(rest) !== ' ') return null;
  let label = trimWS(rest);
  const sep = label.indexOf(' · ');
  if (sep >= 0) label = label.slice(0, sep);
  if (!label) return null;
  return { index: n, label, cursor };
}

export function numberedOptions(lines: string[]): LoginOption[] {
  return lines.map(numberedRow).filter((r): r is NumberedRow => !!r).map(r => ({ index: r.index, label: r.label }));
}

export function wrappedContinuation(line: string, label: string): string | null {
  const t = trimWS(unboxed(line));
  if (!t || isRule(line) || numberedRow(line) || glyphRow(line) || isKeyHintLine(line) || isStatusChrome(line)) return null;
  const opens = chars(label).filter(c => c === '(' || c === '[').length;
  const closes = chars(label).filter(c => c === ')' || c === ']').length;
  if (opens > closes) return t;
  const c = first(t);
  const end = last(label);
  if (c === undefined || !isLower(c) || end === undefined || '.!?:;)]。？'.includes(end)) return null;
  return t;
}

export function joinWrapped(head: string, tail: string): string {
  const e = last(head);
  if (e !== undefined && '(/[-'.includes(e)) return head + tail;
  return head + ' ' + tail;
}

function tailIsFooter(lines: string[], lastAt: number): boolean {
  if (lastAt + 1 >= lines.length) return true;
  return lines.slice(lastAt + 1).filter(l => trimWS(unboxed(l)) !== '' && !isRule(l) && !isKeyHintLine(l)).length <= 3;
}

function cursorColumn(line: string): number | null {
  const s = unboxed(line);
  const lead = count(prefixWhile(s, c => c === ' '));
  const rest = dropFirst(s, lead);
  const g = first(rest);
  if (g === undefined || !CURSOR_GLYPHS.includes(g)) return null;
  const gap = count(prefixWhile(dropFirst(rest), c => isSpaceOrNbsp(c)));
  if (gap < 1) return null;
  return lead + 1 + gap;
}

function numberedMenu(lines: string[], from: number): Menu | null {
  const rows: [number, NumberedRow][] = [];
  lines.forEach((l, i) => { if (i > from) { const r = numberedRow(l); if (r) rows.push([i, r]); } });
  let startAt = -1;
  for (let k = rows.length - 1; k >= 0; k--) if (rows[k][1].index === 1) { startAt = k; break; }
  if (startAt < 0) return null;
  const run = [rows[startAt]];
  for (const r of rows.slice(startAt + 1)) if (r[1].index === run.length + 1) run.push(r);
  const cursor = run.find(r => r[1].cursor);
  if (run.length < 2 || !cursor) return null;
  const labels = run.map(r => r[1].label);
  let lastLine = run[run.length - 1][0];
  for (let k = 0; k < run.length; k++) {
    const limit = k + 1 < run.length ? run[k + 1][0] : Math.min(lines.length, run[k][0] + 4);
    let i = run[k][0] + 1;
    while (i < limit) {
      const more = wrappedContinuation(lines[i], labels[k]);
      if (more == null) break;
      labels[k] = joinWrapped(labels[k], more);
      if (k === run.length - 1) lastLine = i;
      i += 1;
    }
  }
  if (!tailIsFooter(lines, lastLine)) return null;
  return {
    options: run.map((r, k) => ({ index: r[1].index, label: labels[k] })),
    selected: cursor[1].index, firstOffset: run[0][0], lastOffset: lastLine, numbered: true,
  };
}

function unnumberedMenu(lines: string[], from: number): Menu | null {
  let cursorAt = -1;
  for (let i = lines.length - 1; i > from; i--) if (cursorColumn(lines[i]) != null) { cursorAt = i; break; }
  if (cursorAt < 0) return null;
  const col = cursorColumn(lines[cursorAt])!;
  const label = (l: string) => optionMarkerStripped(trimWS(dropFirst(unboxed(l), col)));
  if (!label(lines[cursorAt])) return null;
  for (let i = cursorAt - 1; i >= 0; i--) {
    if (unboxed(lines[i]) !== '') { if (isRule(lines[i])) return null; break; }
  }
  const sentence = (s: string) => s.endsWith('.') || s.endsWith('。');
  const cursorIsSentence = sentence(label(lines[cursorAt]));
  const isOption = (i: number): boolean | null => {
    const raw = unboxed(lines[i]);
    if (!raw || isRule(lines[i])) return null;
    const lead = count(prefixWhile(raw, c => c === ' '));
    if (lead === col) return cursorIsSentence || !sentence(label(lines[i]));
    if (lead > col) return false;
    return null;
  };
  let firstAt = cursorAt, lastAt = cursorAt;
  while (firstAt - 1 > from && isOption(firstAt - 1) != null) firstAt -= 1;
  while (lastAt + 1 < lines.length && isOption(lastAt + 1) != null) lastAt += 1;
  const rows: number[] = [];
  for (let i = firstAt; i <= lastAt; i++) if (i === cursorAt || isOption(i) === true) rows.push(i);
  if (rows.length < 2 || !tailIsFooter(lines, lastAt)) return null;
  const detail = (k: number): string | undefined => {
    const end = k + 1 < rows.length ? rows[k + 1] : lastAt + 1;
    const parts: string[] = [];
    for (let i = rows[k] + 1; i < end; i++) {
      if (isOption(i) !== false) continue;
      const t = trimWS(unboxed(lines[i]));
      if (t) parts.push(t);
    }
    const text = parts.join(' ');
    return text || undefined;
  };
  const options = rows.map((at, k) => {
    const o: LoginOption = { index: k + 1, label: label(lines[at]) };
    const d = detail(k);
    if (d !== undefined) o.detail = d;
    return o;
  });
  const sel = rows.indexOf(cursorAt);
  return { options, selected: sel >= 0 ? sel + 1 : undefined, firstOffset: rows[0] ?? cursorAt, lastOffset: lastAt, numbered: false };
}

/** The numbered options of a dialog that is up RIGHT NOW (see the Swift). */
export function liveMenu(lines: string[], from: number): Menu | null {
  let lastGlyph = -1;
  for (let i = lines.length - 1; i > from; i--) if (glyphRow(lines[i])) { lastGlyph = i; break; }
  const menu = numberedMenu(lines, from) ?? unnumberedMenu(lines, from);
  if (!menu) return null;
  if (lastGlyph >= 0 && lastGlyph > menu.lastOffset) return null;
  return menu;
}

export function partialDialog(lines: string[]): { firstRow: number; footer: number } | null {
  let lastAt = -1;
  for (let i = lines.length - 1; i >= 0; i--) if (trimWS(unboxed(lines[i])) !== '') { lastAt = i; break; }
  if (lastAt < 0) return null;
  let footer: number | null = null;
  let i = lastAt;
  while (i >= 0 && i >= lastAt - 2 && (isKeyHintLine(lines[i]) || isRule(lines[i]) || trimWS(unboxed(lines[i])) === '')) {
    if (isSelectionHint(lines[i])) footer = i;
    i -= 1;
  }
  if (footer == null) return null;
  const rows: number[] = [];
  let j = footer - 1;
  while (j >= 0 && j >= footer - 8) {
    const t = trimWS(unboxed(lines[j]));
    if (numberedRow(lines[j]) || cursorColumn(lines[j]) != null) rows.push(j);
    else if (rows.length && (t === '' || isRule(lines[j]))) break;
    else if (!rows.length && t !== '' && !isKeyHintLine(lines[j]) && !isRule(lines[j]) && j < footer - 3) break;
    j -= 1;
  }
  if (!rows.length) return null;
  return { firstRow: Math.min(...rows), footer };
}

/** Agents whose dialogs replace their input box (AgentScreen.dialogReplacesComposer). */
const DIALOG_REPLACES_COMPOSER = ['claude', 'codex'];

/** The row of the agent's live input box, -1 when none shows. */
export function composerRow(lines: string[], agent?: string | null): number {
  if (!agent || !DIALOG_REPLACES_COMPOSER.includes(agent)) return -1;
  let at = lines.length - 1;
  while (at >= 0 && !glyphRow(lines[at])) at--;
  if (at < 0) return -1;
  const ruled = at > 0 && (isRule(lines[at - 1]) || trimWS(lines[at - 1]).startsWith('───'));
  if (numberedRow(lines[at])) {
    // Alone between Claude's two rules: a message being typed that starts "1.".
    if (agent !== 'claude' || !ruled) return -1;
    for (const l of lines.slice(at + 1, at + 9)) {
      if (numberedRow(l)) return -1;
      if (isRule(l)) return at;
    }
    return -1;
  }
  if (ruled) return at;
  return agent === 'codex' && first(trimWS(unboxed(lines[at]))) === '›' ? at : -1;
}

export function checklist(lines: string[]): Checklist | null {
  interface Row { at: number; label: string; checked: boolean; cursor: boolean }
  const row = (i: number): Row | null => {
    let s = trimWS(unboxed(lines[i]));
    let cursor = false;
    const g = first(s);
    if (g !== undefined && (CURSOR_GLYPHS.includes(g) || g === '>')) {
      cursor = true;
      s = dropWhile(dropFirst(s), c => isSpaceOrNbsp(c));
    }
    const digits = prefixWhile(s, isNumber);
    if (digits && chars(s)[count(digits)] === '.') s = dropWhile(dropFirst(s, count(digits) + 1), c => c === ' ');
    const a = chars(s);
    if (a[0] !== '[' || a.length < 4) return null;
    const mark = a[1];
    if (a[2] !== ']') return null;
    const ticks = ['✔', '✓', 'x', 'X', '*', '■', '●'];
    if (!(mark === ' ' || ticks.includes(mark))) return null;
    const label = trimWS(a.slice(3).join(''));
    if (!label) return null;
    return { at: i, label, checked: mark !== ' ', cursor };
  };
  let lastAt = -1;
  for (let i = lines.length - 1; i >= 0; i--) if (row(i)) { lastAt = i; break; }
  if (lastAt < 0) return null;
  const rows: Row[] = [];
  for (let i = lastAt; i >= 0; i--) { const r = row(i); if (!r) break; rows.unshift(r); }
  let submit: string | undefined;
  let submitFocused = false;
  let end = lastAt;
  let b = -1;
  for (let i = lastAt + 1; i < lines.length; i++) if (trimWS(unboxed(lines[i])) !== '') { b = i; break; }
  if (b >= 0 && b <= lastAt + 2 && !isRule(lines[b])) {
    let t = trimWS(unboxed(lines[b]));
    const g = first(t);
    if (g !== undefined && CURSOR_GLYPHS.includes(g)) {
      submitFocused = true;
      t = dropWhile(dropFirst(t), c => isSpaceOrNbsp(c));
    }
    if (t && count(t) <= 40 && !t.includes('·') && !t.endsWith('.')) { submit = t; end = b; }
    else submitFocused = false;
  }
  if (!tailIsFooter(lines, end)) return null;
  const ci = rows.findIndex(r => r.cursor);
  const cursor = ci >= 0 ? ci : undefined;
  if (cursor === undefined && !submitFocused) return null;
  return {
    options: rows.map((r, k) => ({ index: k + 1, label: r.label })),
    checked: rows.map(r => r.checked), cursor, submitLabel: submit,
    firstOffset: rows[0]?.at ?? lastAt, lastOffset: end,
  };
}

export function checklistKeys(c: Checklist, want: boolean[]): string[] {
  const n = c.checked.length;
  let at = c.cursor ?? n;
  const keys: string[] = [];
  const move = (i: number) => { for (let k = 0; k < Math.abs(i - at); k++) keys.push(i > at ? 'Down' : 'Up'); at = i; };
  for (let i = 0; i < n; i++) if (i < want.length && want[i] !== c.checked[i]) { move(i); keys.push('Space'); }
  if (c.submitLabel !== undefined) move(n);
  keys.push('Enter');
  return keys;
}

export function dataRetentionRange(lines: string[]): [number, number] | null {
  const start = lines.findIndex(l0 => { const l = l0.toLowerCase(); return l.includes('help improve grok') || (l.includes('[opt in]') && l.includes('[opt out]')); });
  if (start < 0) return null;
  let end = start;
  for (let i = start + 1; i < lines.length && i <= start + 9; i++) {
    const l = trimWS(unboxed(lines[i]));
    if (!l) break;
    end = i;
    if (l.toLowerCase().includes('privacy policy')) break;
  }
  return [start, end];
}

export function dataRetentionNotice(lines: string[]): string | null {
  const r = dataRetentionRange(lines);
  if (!r) return null;
  return lines.slice(r[0] + 1, r[1] + 1)
    .map(l => trimWS(unboxed(l).split('[Opt out]').join('').split('[Opt in]').join('')))
    .filter(hasLetter).join(' ');
}

export function title(lines: string[], end: number): string {
  const above = lines.slice(Math.max(0, end - 12), end).reverse();
  const banner = dataRetentionRange(lines);
  const bannerText = banner ? lines.slice(banner[0], banner[1] + 1) : null;
  const prose = (l: string): string | null => {
    const t = deglyphed(trimWS(unboxed(l)));
    if (!t || count(t) > 90 || !hasLetter(t) || isStatusChrome(l) || isKeyHintLine(unboxed(l))
      || (bannerText ? bannerText.some(b => b.includes(l)) : false)
      || t.startsWith('·') || t.startsWith('•') || t.startsWith('-') || t.startsWith('—')) return null;
    return t;
  };
  const q = above.map(prose).filter((x): x is string => x != null).find(x => x.endsWith('?') || x.endsWith('？'));
  if (q) return q;
  const edge = above.find(l => trimWS(l).startsWith('╭'));
  if (edge !== undefined) {
    const t = edge.replace(/^[ ╭╮─┬]+|[ ╭╮─┬]+$/gu, '');
    if (hasLetter(t)) return t;
  }
  let pick = above.findIndex(l => { const p = prose(l); return p != null && !p.includes('://'); });
  if (pick < 0) pick = above.findIndex(l => prose(l) != null);
  if (pick < 0) return '';
  let top = pick;
  while (top + 1 < above.length && prose(above[top + 1]) != null) top += 1;
  return prose(above[top]) ?? '';
}

export function context(lines: string[], firstAt: number, ttl: string): string {
  const edge = (l: string) => (isRule(l) || isBoxEdge(l)) && !l.includes('╌') && !l.includes('┄');
  const floor = Math.max(0, firstAt - 12);
  let start = floor;
  for (let i = firstAt - 1; i >= 0; i--) if (edge(lines[i])) { start = i + 1; break; }
  if (start <= floor && ttl) {
    let t = -1;
    for (let i = firstAt - 1; i >= floor; i--) if (deglyphed(trimWS(unboxed(lines[i]))) === ttl) { t = i; break; }
    if (t >= 0) {
      let top = t;
      while (top - 1 >= floor && trimWS(unboxed(lines[top - 1])) !== '') top -= 1;
      start = top;
    }
  }
  const banner = dataRetentionRange(lines);
  const out: string[] = [];
  for (let i = Math.max(start, floor); i < firstAt; i++) {
    if (banner && i >= banner[0] && i <= banner[1]) continue;
    if (isStatusChrome(lines[i]) || isKeyHintLine(unboxed(lines[i]))) continue;
    const t = deglyphed(trimWS(unboxed(lines[i])));
    if (t && t !== ttl && hasLetter(t)) out.push(t);
  }
  return out.join('\n');
}

// ── Sign-in shapes ─────────────────────────────────────────────────────

interface SignInPage { kind: 'authorize' | 'device'; hosts: string[]; paths: string[]; clientIDs?: string[]; codePages?: string[]; requiredQuery?: string }
const CLAUDE_CLIENT_ID = '9d1c250a-e61b-44d9-88ed-5944d1962f5e';
const CLAUDE_PAGES: SignInPage[] = [{
  kind: 'authorize', hosts: ['claude.ai', 'claude.com', 'platform.claude.com', 'console.anthropic.com'],
  paths: ['/oauth/authorize', '/cai/oauth/authorize'], clientIDs: [CLAUDE_CLIENT_ID],
  codePages: ['platform.claude.com', 'console.anthropic.com'],
}];
const CODEX_PAGES: SignInPage[] = [
  { kind: 'device', hosts: ['auth.openai.com'], paths: ['/codex/device'] },
  { kind: 'authorize', hosts: ['auth.openai.com'], paths: ['/oauth/authorize'] },
];
const SIGN_IN_PAGES: Record<string, SignInPage[]> = {
  claude: CLAUDE_PAGES,
  codex: CODEX_PAGES,
  grok: [
    { kind: 'device', hosts: ['accounts.x.ai', 'auth.x.ai'], paths: ['/oauth2/device'] },
    { kind: 'authorize', hosts: ['accounts.x.ai', 'auth.x.ai'], paths: ['/oauth2/auth', '/oauth2/authorize'] },
  ],
  kimi: [{
    kind: 'device', hosts: ['auth.kimi.ai', 'kimi.ai', 'www.kimi.ai', 'auth.kimi.com', 'kimi.com', 'www.kimi.com'],
    paths: ['/device', '/authorize_device', '/code/authorize_device', '/api/oauth/authorize_device'],
  }],
  hermes: [{ kind: 'device', hosts: ['portal.nousresearch.com'], paths: ['/manage-subscription'], requiredQuery: 'user_code' }],
  muse: [{ kind: 'device', hosts: ['auth.meta.com'], paths: ['/oauth/device', '/oauth/device/'], requiredQuery: 'code' }],
  omp: [...CLAUDE_PAGES, ...CODEX_PAGES, { kind: 'authorize', hosts: ['accounts.google.com'], paths: ['/o/oauth2/auth', '/o/oauth2/v2/auth'] }],
};

const isLoopback = (h: string) => h === 'localhost' || h === '127.0.0.1' || h === '::1' || h === '[::1]';

function parseURL(u: string): URL | null { try { return new URL(u); } catch { return null; } }

export function signInHost(url: string): string | null {
  const u = parseURL(url);
  if (!u || u.protocol !== 'https:' || !u.hostname || u.username || u.password) return null;
  return u.hostname.toLowerCase();
}

function signInPage(url: string, agent?: string | null): SignInPage | null {
  const host = signInHost(url);
  const u = parseURL(url);
  if (!host || !u) return null;
  const path = u.pathname.toLowerCase();
  const pages = (agent && SIGN_IN_PAGES[agent]) || Object.values(SIGN_IN_PAGES).flat();
  for (const page of pages) {
    if (!page.hosts.includes(host) || !page.paths.includes(path)) continue;
    if (page.requiredQuery && !(u.searchParams.get(page.requiredQuery) ?? '')) continue;
    if (page.kind === 'device') return page;
    if (page.clientIDs && !page.clientIDs.includes(u.searchParams.get('client_id') ?? '')) continue;
    const r = parseURL(u.searchParams.get('redirect_uri') ?? '');
    const rh = r?.hostname.toLowerCase();
    if (!r || !rh) continue;
    if (isLoopback(rh) || (r.protocol === 'https:' && (page.codePages ?? []).includes(rh))) return page;
  }
  return null;
}

export function signInURL(lines: string[], agent?: string | null): string | null {
  for (const line of lines) {
    let rest = line;
    for (;;) {
      const r = rest.indexOf('https://');
      if (r < 0) break;
      const m = /^\S+/.exec(rest.slice(r));
      const url = m ? m[0] : '';
      const before = rest.slice(0, r);
      const lb = last(before);
      if (lb !== undefined && '"\'`=(<['.includes(lb)) break;
      if (/["'`]/.test(before)) break;
      rest = rest.slice(r + url.length);
      if (signInPage(url, agent)) return url;
    }
  }
  return null;
}

function quoted(line: string, at: number, len: number): boolean {
  const before = line.slice(0, at), after = line.slice(at + len);
  if (/["`]/.test(before) || before.endsWith("'")) return true;
  return (after.split('"').length - 1) % 2 === 1 || (after.split('`').length - 1) % 2 === 1;
}

function isStatusMention(line: string, at: number): boolean {
  let bodyStart = 0;
  const a = line;
  while (bodyStart < a.length) {
    const c = a[bodyStart];
    const cp = c.codePointAt(0)!;
    if (/\s/.test(c) || '│┃|>❯›▶●⎿✗✘⚠•*■'.includes(c) || (cp >= 0x2500 && cp <= 0x257F)) bodyStart++;
    else break;
  }
  let body = a.slice(bodyStart);
  let offset = bodyStart;
  const dm = /^[0-9]+[.)]/.exec(body);
  if (dm) {
    const after = body.slice(dm[0].length);
    const trimmed = after.replace(/^\s+/, '');
    offset += dm[0].length + (after.length - trimmed.length);
    body = trimmed;
  }
  if (body.startsWith('#') || body.startsWith('//') || body.startsWith('+') || body.startsWith('-')) return false;
  if (/^\d+\s*[+-]/.test(body)) return false;
  if (offset === at) return true;
  const lead = line.slice(offset, at);
  return lead.endsWith('· ') || lead.endsWith('error: ') || lead.endsWith('error:');
}

export function loginShown(lines: string[], agent?: string | null): boolean {
  const ps = phrases('login', agent);
  const dialogFrom = composerRow(lines, agent) + 1;
  for (const [i, raw] of lines.entries()) {
    const line = normalize(raw);
    for (const p of ps) {
      const r = line.indexOf(p);
      if (r < 0) continue;
      if (quoted(line, r, p.length)) continue;
      if (!EVERYDAY_LOGIN.has(p)) {
        if (i >= dialogFrom) return true;
        continue;
      }
      if (isStatusMention(line, r)) return true;
    }
  }
  return false;
}

export function deviceCode(lines: string[]): string | null {
  const re = /(?:^|:\s*)([A-Z0-9]{4}-[A-Z0-9]{4,6})$/;
  for (const line of [...lines].reverse()) {
    const t = trimWS(unboxed(line));
    if (count(t) > 60) continue;
    const m = re.exec(t);
    if (!m) continue;
    const parts = m[0].split(':');
    const code = trimWS(parts[parts.length - 1] ?? '');
    if (/[A-Za-z]/.test(code)) return code;
  }
  return null;
}

export function wantsPastedCode(url: string): boolean {
  const page = signInPage(url, null);
  if (!page || page.kind !== 'authorize') return false;
  const r = parseURL(parseURL(url)?.searchParams.get('redirect_uri') ?? '');
  const rh = r?.hostname.toLowerCase();
  return !!rh && (page.codePages ?? []).includes(rh);
}

export function folder(lines: string[]): string | null {
  const isFile = (s: string) => s.endsWith('.log') || s.includes('/logs/');
  const trimmed = lines.map(l => trimWS(unboxed(l)));
  const p = trimmed.find(t => t.startsWith('/') && !t.includes(' ') && !isFile(t));
  if (p !== undefined) return p;
  const w = trimmed.join(' ').split(' ').find(t => (t.startsWith('/home/') || t.startsWith('/root/') || t.startsWith('/Users/')) && !isFile(t));
  return w !== undefined ? w.replace(/^[.,:;)]+|[.,:;)]+$/g, '') : null;
}

// ── TerminalPrompt / SessionFailure / TerminalScan ──────────────────────

export type PromptKind = 'trust' | 'login' | 'picker' | 'checklist' | 'notice';

export interface TerminalPrompt {
  kind: PromptKind;
  detail: string;
  canAnswerTrust: boolean;
  trustKeys: string[];
  loginMethods: LoginOption[];
  authURL?: string;
  awaitingCode: boolean;
  deviceCode?: string;
  title: string;
  options: LoginOption[];
  selectedOption?: number;
  checklist?: Checklist;
  privacyNotice?: string;
  partial: boolean;
}

function prompt(p: Partial<TerminalPrompt> & { kind: PromptKind }): TerminalPrompt {
  return {
    detail: '', canAnswerTrust: false, trustKeys: ['Down', 'Enter'], loginMethods: [], awaitingCode: false,
    title: '', options: [], partial: false, ...p,
  };
}

export function promptHeadline(p: TerminalPrompt): string {
  switch (p.kind) {
    case 'trust': return 'The agent is waiting for you to trust this folder';
    case 'login': return 'Sign in to Claude';
    case 'picker': case 'checklist': return p.title || 'The agent is asking';
    case 'notice': return p.title;
  }
}

/** The keystrokes that pick option `index`: arrow moves from the
 *  highlighted row (the first one when unknown), then Enter. */
export function keysPicking(p: TerminalPrompt, index: number): string[] {
  const from = p.selectedOption ?? p.options[0]?.index ?? 1;
  const moves = index - from;
  return [...Array(Math.abs(moves)).fill(moves > 0 ? 'Down' : 'Up'), 'Enter'];
}

export function isBlanketApproval(label: string): boolean {
  const l = normalize(label);
  return ["don't ask again", 'always-approve', 'always approve', 'always allow',
    'for this session', 'for the rest of the session', 'yolo'].some(x => l.includes(x));
}

/** One-off answers first, the blanket approvals last. */
export function cardOptions(p: TerminalPrompt): LoginOption[] {
  return [...p.options.filter(o => !isBlanketApproval(o.label)), ...p.options.filter(o => isBlanketApproval(o.label))];
}

export function cardHighlight(p: TerminalPrompt): number | undefined {
  const current = p.selectedOption ?? p.options[0]?.index;
  if (current === undefined) return undefined;
  const row = p.options.find(o => o.index === current);
  if (!row) return undefined;
  if (!isBlanketApproval(row.label)) return current;
  return p.options.find(o => { const l = normalize(o.label); return !isBlanketApproval(o.label) && (l.includes('once') || l.startsWith('yes')); })?.index;
}

/** The last N lines of a snapshot (blank rows below the content dropped). */
export function terminalTail(screen: string, n = 45): string[] {
  const lines = screen.split(/\r\n|\r|\n/);
  while (lines.length && trimWS(lines[lines.length - 1]) === '') lines.pop();
  return lines.slice(-n);
}

function detectDialog(tail: string[], agent?: string | null): TerminalPrompt | null {
  const lines = tail.map(l => l.replace(/\s+$/u, ''));
  const screen = lines.slice(composerRow(lines, agent) + 1).join('\n');
  const low = normalize(screen);
  const url = signInURL(lines, agent);
  const loginWords = loginShown(lines, agent);
  if (url != null || loginWords) {
    return prompt({
      kind: 'login', loginMethods: numberedOptions(lines), authURL: url ?? undefined,
      awaitingCode: (url != null && wantsPastedCode(url)) || low.includes('paste code here') || low.includes('paste the authorization code'),
      deviceCode: deviceCode(lines) ?? undefined,
    });
  }
  const kimiWarningOnly = low.includes('folder is not trusted') && !low.includes("don't trust") && !low.includes('❯ trust');
  if (matches(screen, 'trust', agent) && !kimiWarningOnly) {
    const dir = folder(lines) ?? 'this folder';
    if (low.includes('yes, i trust this folder')) {
      return prompt({ kind: 'trust', detail: dir, canAnswerTrust: true, trustKeys: ['Down', 'Enter'] });
    }
    const menu = liveMenu(lines, -1);
    if (menu) {
      const asked = title(lines, menu.firstOffset);
      return prompt({ kind: 'picker', detail: dir, title: asked || 'Trust this folder?', options: menu.options, selectedOption: menu.selected });
    }
    return prompt({ kind: 'trust', detail: dir, canAnswerTrust: low.includes('yes, continue') || low.includes('enter or y to trust'), trustKeys: ['Enter'] });
  }
  const list = checklist(lines);
  if (list) {
    const body = context(lines, list.firstOffset, '').split('\n');
    return prompt({ kind: 'checklist', detail: body.slice(1).join('\n'), title: body[0] ?? '', options: list.options, checklist: list });
  }
  const menu = liveMenu(lines, -1);
  if (menu) {
    const footer = lines.slice(menu.lastOffset + 1).join(' ');
    if (matches(footer, 'questionFooter', agent)) return null;
    const t = title(lines, menu.firstOffset);
    return prompt({ kind: 'picker', detail: context(lines, menu.firstOffset, t), title: t, options: menu.options, selectedOption: menu.selected });
  }
  const partial = partialDialog(lines);
  if (partial) {
    const t = title(lines, partial.firstRow);
    const ctx = context(lines, partial.firstRow, t);
    const rows = lines.slice(partial.firstRow, partial.footer).map(l => trimWS(unboxed(l)))
      .filter(r => r && !isRule(r) && !isKeyHintLine(r));
    return prompt({ kind: 'picker', detail: [ctx, ...rows].filter(Boolean).join('\n'), title: t, partial: true });
  }
  return null;
}

export function detectPrompt(tail: string[], agent?: string | null): TerminalPrompt | null {
  const lines = tail.map(l => l.replace(/\s+$/u, ''));
  const notice = dataRetentionNotice(lines);
  const p = detectDialog(tail, agent);
  if (!p) return notice != null ? prompt({ kind: 'notice', detail: notice, title: 'Grok asks whether xAI may keep your coding data', privacyNotice: notice }) : null;
  if (notice != null) p.privacyNotice = notice;
  return p;
}

export type FailureKind = 'auth' | 'quota' | 'generic' | 'blocked';
/** How sure the screen makes a failure (SessionFailure.Evidence). */
export type Evidence = 'recorded' | 'errorLine' | 'wording';
export interface SessionFailure { kind: FailureKind; detail: string; blockedBy?: BromureBlock; evidence?: Evidence }

/** SessionFailure.headline. */
export function failureHeadline(f: SessionFailure): string {
  switch (f.kind) {
    case 'auth': return "The agent couldn't authenticate";
    case 'quota': return 'The agent hit a usage limit';
    case 'generic': return 'The agent stopped with an error';
    case 'blocked': return bromureBlockHeadline(f.blockedBy ?? 'unknown');
  }
}

export function cleanLine(line: string): string {
  const gutter = '│┃|>•*✗✘⎿⏺●─╮╯╭╰ ';
  const isArt = (c: string) => gutter.includes(c) || Array.from(c).every(ch => { const v = ch.codePointAt(0)!; return (v >= 0x2500 && v <= 0x259F) || /\s/u.test(ch); });
  let a = chars(line);
  while (a.length && isArt(a[0])) a = a.slice(1);
  while (a.length && isArt(a[a.length - 1])) a = a.slice(0, -1);
  const out = trimWS(a.join(''));
  if (!/[\p{L}\p{N}]/u.test(out)) return '';
  return count(out) > 160 ? chars(out).slice(0, 160).join('') + '…' : out;
}

/** The launcher's "[bromure-ac] <tool> exited with status N": what the
 *  agent said before it went (AgentSessionEngine.earlyExitReason). */
export function earlyExitReason(screen: string, tool?: string): string | null {
  const lines = screen.split('\n').map(l => trimWS(l.replace(/(\x1b|\\?0?33)?\[[0-9;]*m/g, '')));
  const marker = tool ? `[bromure-ac] ${tool} exited with status` : null;
  let i = -1;
  for (let k = lines.length - 1; k >= 0; k--) {
    const l = lines[k];
    if (marker ? l.includes(marker) : /\[bromure-ac\] \S+ exited with status/.test(l)) { i = k; break; }
  }
  if (i < 0) return null;
  let start = 0;
  for (let k = i - 1; k >= 0; k--) if (lines[k].includes('[bromure-ac] starting')) { start = k + 1; break; }
  const printed = lines.slice(start, i).filter(l => l && !l.includes('[bromure-ac]') && /[\p{L}\p{N}]/u.test(l));
  const errorish = /\b(error|failed|fatal|not found|no such|cannot|can't|invalid|no conversation|no model)\b/i;
  const said = [...printed].reverse().find(l => errorish.test(l)) ?? printed[printed.length - 1];
  const reason = said ?? lines[i].replace('[bromure-ac] ', '');
  return count(reason) > 200 ? chars(reason).slice(0, 200).join('') + '…' : reason;
}

/** What a screen line can be worth as an error; null when it can't be the
 *  agent's own message (SessionFailure.lineEvidence). */
export function lineEvidence(raw: string): Evidence | null {
  const u = trimWS(unboxed(raw));
  if ('❯›>'.includes(first(u) ?? ' ')) return null;
  const body = u.replace(/^[\s●⏺⎿✗✘⚠•*■∗·✻✽✶✳✢]+/u, '').toLowerCase();
  if (body.startsWith('#') || body.startsWith('//') || body.startsWith('+')) return null;
  if (/^\d+\s*[+-]\s|^\S+:\d+[:-]/.test(body)) return null;
  return /^((api|stream|request|fatal|provider|network) )?error\b|^(http )?[45]\d\d\b|^unexpected status|^[a-z_]+_error\b/.test(body)
    ? 'errorLine' : 'wording';
}

function onlyQuoted(line: string, topic: Topic, agent?: string | null): boolean {
  const t = normalize(line);
  for (const p of phrases(topic, agent)) {
    const r = t.indexOf(p);
    if (r < 0) continue;
    const before = t.slice(0, r);
    if ((before.split('"').length - 1) % 2 === 0 && (before.split('`').length - 1) % 2 === 0) return false;
  }
  return true;
}

export function detectFailure(tail: string[], agent?: string | null): SessionFailure | null {
  let evidence: Evidence = 'wording';
  const match = (topic: Topic): string | null => {
    for (const raw of [...tail].reverse()) {
      const line = trimWS(raw);
      if (!line) continue;
      if (!matches(line, topic, agent)) continue;
      const e = lineEvidence(raw);
      if (!e || (e === 'wording' && onlyQuoted(line, topic, agent))) continue;
      evidence = e;
      return cleanLine(line);
    }
    return null;
  };
  for (const raw of [...tail].reverse()) {
    const b = bromureBlockOf(raw);
    if (b) return { kind: 'blocked', detail: cleanLine(raw), blockedBy: b };
  }
  let d = match('quota'); if (d != null) return { kind: 'quota', detail: d, evidence };
  d = match('auth'); if (d != null) return { kind: 'auth', detail: d, evidence };
  const early = earlyExitReason(tail.join('\n'));
  if (early != null) return { kind: 'generic', detail: cleanLine(early) };
  d = match('generic'); if (d != null) return { kind: 'generic', detail: d, evidence };
  return null;
}

/** Whether the conversation itself says this terminal line (SessionFailure.echoed). */
function echoed(line: string, items: TranscriptItem[]): boolean {
  const norm = (x: string) => x.toLowerCase().replace(/[^\p{L}\p{N}]/gu, '');
  const d = norm(line);
  if (d.length < 8) return false;
  const probe = d.slice(Math.max(0, Math.floor((d.length - 32) / 2))).slice(0, 32);
  const cap = 16_384;
  for (const { kind: k } of items.slice(-30).reverse()) {
    const text = k.t === 'assistantText' || k.t === 'thinking' || k.t === 'userText' ? k.text
      : k.t === 'toolResult' ? k.content : k.t === 'toolUse' ? k.detail : null;
    if (text == null) continue;
    if (text.length <= cap * 2 ? norm(text).includes(probe)
      : norm(text.slice(0, cap)).includes(probe) || norm(text.slice(-cap)).includes(probe)) return true;
  }
  return false;
}

/** The model has answered since the user's latest prompt (SessionFailure.modelAnswered). */
function modelAnswered(items: TranscriptItem[]): boolean {
  for (const { kind: k } of [...items].reverse()) {
    if (k.t === 'userText') return false;
    if (k.t === 'toolUse' || k.t === 'thinking' || k.t === 'question' || k.t === 'todo') return true;
    if (k.t === 'assistantText'
      && (lineEvidence(k.text.split(/\r?\n/).find(Boolean) ?? '') !== 'errorLine' || !matches(k.text, 'auth', null))) return true;
  }
  return false;
}

/** A failure read off the screen is the agent's state, not the
 *  conversation showing on the same screen (SessionFailure.stands). */
export function failureStands(f: SessionFailure, items: TranscriptItem[], busy: boolean): boolean {
  if (!f.evidence || f.evidence === 'recorded') return true;
  const last = [...items].reverse().find(i => i.kind.t !== 'todo');
  if (last?.kind.t === 'toolUse' || echoed(f.detail, items)) return false;
  if (f.evidence === 'errorLine') return !modelAnswered(items) || f.detail.toLowerCase().includes('retry');
  return !busy && !modelAnswered(items);
}

export type TerminalState = { t: 'prompt'; p: TerminalPrompt } | { t: 'failure'; f: SessionFailure };

/** A blocking prompt wins over an error banner. */
export function classify(screen: string, agent?: string | null): TerminalState | null {
  const tail = terminalTail(screen);
  const p = detectPrompt(tail, agent);
  if (p) return { t: 'prompt', p };
  const f = detectFailure(tail, agent);
  if (f) return { t: 'failure', f };
  return null;
}
