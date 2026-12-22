// The charts and diagrams an agent writes as text: a Vega-Lite spec
// (`show_chart`) and a ```mermaid fence, drawn by the Mac's own bundled
// libraries (VegaRenderer in DisplayCards.swift, MermaidFence.swift), which are
// fetched when the first one appears. What an agent writes isn't trusted:
// Vega runs its expressions in its interpreter (no eval) and loads nothing,
// and a Mermaid drawing is shown as an image, where nothing can run. Until it's
// drawn, or if it can't be, its source is shown.

import { useEffect, useRef, useState, type ReactNode } from 'react';
import vega from '../../../../../Sources/AgentCoding/Resources/vega/vega.min.js?url';
import vegaLite from '../../../../../Sources/AgentCoding/Resources/vega/vega-lite.min.js?url';
import vegaEmbed from '../../../../../Sources/AgentCoding/Resources/vega/vega-embed.min.js?url';
import mermaid from '../../../../../Sources/AgentCoding/Resources/mermaid/mermaid.min.js?url';

const scripts = new Map<string, Promise<void>>();
function script(url: string): Promise<void> {
  let p = scripts.get(url);
  if (!p) {
    p = new Promise<void>((done, fail) => {
      const s = document.createElement('script');
      s.src = url;
      s.onload = () => done();
      s.onerror = () => { scripts.delete(url); s.remove(); fail(new Error('not loaded')); };
      document.head.append(s);
    });
    scripts.set(url, p);
  }
  return p;
}

function useDark(): boolean {
  const read = () => document.documentElement.dataset.theme === 'dark';
  const [dark, setDark] = useState(read);
  useEffect(() => {
    const watch = new MutationObserver(() => setDark(read()));
    watch.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    setDark(read());
    return () => watch.disconnect();
  }, []);
  return dark;
}

/** VegaRenderer.theme (DisplayCards.swift): keep the two alike. */
function vegaTheme(dark: boolean) {
  const ink = (a: number) => `rgba(${dark ? '255,255,255' : '0,0,0'},${a})`;
  const set = dark ? ['#7480ff', '#00a888', '#e76624', '#2b97cc', '#e24d8b', '#d28e05']
    : ['#5866fe', '#00b894', '#f47230', '#1f9bd1', '#e24d8b', '#f2a600'];
  const label = { labelColor: ink(0.6), titleColor: ink(0.6), labelFontSize: 11, titleFontSize: 11 };
  return {
    background: null, font: getComputedStyle(document.body).fontFamily, view: { stroke: null }, mark: { color: set[0] },
    bar: { cornerRadiusEnd: 4 }, scale: { bandPaddingInner: 0.3, offsetBandPaddingInner: 0.08 }, axisQuantitative: { tickCount: 5 },
    line: { strokeWidth: 2, strokeCap: 'round', strokeJoin: 'round' },
    area: { fillOpacity: 0.22, line: true }, point: { filled: true, size: 60 }, circle: { size: 60 },
    axis: { ...label, labelColor: ink(0.55), titleColor: ink(0.55), domain: false, ticks: false, gridColor: ink(0.07),
      titleFontWeight: 500, labelPadding: 7, titlePadding: 10 },
    axisX: { grid: false }, legend: { ...label, titleFontWeight: 500, symbolType: 'circle', symbolSize: 60 }, header: label,
    title: { anchor: 'start', fontSize: 13, fontWeight: 600, color: ink(0.85), subtitleColor: ink(0.55), offset: 12 },
    range: { category: set, ordinal: { scheme: [dark ? '#242935' : '#e4e7fd', set[0]] },
      heatmap: [dark ? '#242935' : '#f3f4f9', set[0]], ramp: [dark ? '#242935' : '#e4e7fd', set[0]] },
  };
}

/** VegaRenderer's `ring`: a pie is drawn as the rings Mods have, unless the
 *  spec says how. */
export function ring(v: any) {
  if (!v || typeof v !== 'object') return;
  const m = typeof v.mark === 'string' ? { type: v.mark } : v.mark;
  if (m?.type === 'arc' && m.innerRadius === undefined && m.outerRadius === undefined && !v.encoding?.radius && !v.encoding?.radius2)
    v.mark = { cornerRadius: 6, padAngle: 0.025, ...m, innerRadius: { expr: 'min(width, height) * 0.36' }, outerRadius: { expr: 'min(width, height) * 0.48' } };
  for (const k of ['layer', 'concat', 'hconcat', 'vconcat']) if (Array.isArray(v[k])) v[k].forEach(ring);
  ring(v.spec);
}

const refuse = () => Promise.reject(new Error('Charts load nothing.'));

export function VegaChart({ spec, fallback }: { spec: string; fallback: ReactNode }) {
  const host = useRef<HTMLDivElement>(null);
  const dark = useDark();
  const [drawn, setDrawn] = useState(false);
  useEffect(() => {
    let gone = false, result: any;
    (async () => {
      await script(vega);
      await script(vegaLite);
      await script(vegaEmbed);
      if (gone || !host.current) return;
      const s = JSON.parse(spec);
      s.width ??= 'container';
      s.autosize ??= { type: 'fit', contains: 'padding' };
      ring(s);
      // The spec's own embed options would win over these.
      if (s.usermeta) delete s.usermeta.embedOptions;
      const r = await (window as any).vegaEmbed(host.current, s, {
        actions: false, renderer: 'svg', ast: true, config: vegaTheme(dark), loader: { load: refuse, sanitize: refuse, http: refuse, file: refuse },
      });
      if (gone) r.finalize(); else { result = r; setDrawn(true); }
    })().catch(() => { if (!gone) setDrawn(false); });
    return () => { gone = true; result?.finalize(); };
  }, [spec, dark]);
  return <>
    <div ref={host} className="chat-vega" style={drawn ? undefined : { height: 0, overflow: 'hidden' }} />
    {!drawn && fallback}
  </>;
}

let count = 0;
// One at a time: Mermaid's settings are global.
let queue: Promise<unknown> = Promise.resolve();
const drawings = new Map<string, { src: string; width: number }>();

async function drawMermaid(source: string, dark: boolean) {
  await script(mermaid);
  const m = (window as any).mermaid;
  // Labels as SVG text: an image can't hold HTML ones everywhere.
  m.initialize({ startOnLoad: false, securityLevel: 'strict', theme: dark ? 'dark' : 'default', htmlLabels: false,
    flowchart: { htmlLabels: false }, fontFamily: 'system-ui, "Helvetica Neue", Arial, sans-serif' });
  const id = 'mermaid-' + ++count;
  try {
    const { svg } = await m.render(id, source);
    const root = new DOMParser().parseFromString(svg, 'text/html').querySelector('svg')!;
    const box = root.viewBox.baseVal;
    root.setAttribute('width', String(box.width));
    root.setAttribute('height', String(box.height));
    return { src: 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(new XMLSerializer().serializeToString(root)), width: box.width };
  } finally {
    // What a parse error leaves behind.
    document.getElementById(id)?.remove();
    document.getElementById('d' + id)?.remove();
  }
}

export function MermaidDiagram({ source, fallback }: { source: string; fallback: ReactNode }) {
  const dark = useDark();
  const key = (dark ? 'd' : 'l') + source;
  const [, redraw] = useState(0);
  const done = drawings.get(key);
  useEffect(() => {
    if (drawings.has(key)) return;
    let gone = false;
    // A reply still being written changes many times a second.
    const wait = setTimeout(() => {
      const run = queue.then(() => gone ? undefined : drawMermaid(source, dark));
      queue = run.catch(() => {});
      run.then(d => {
        if (!d) return;
        if (drawings.size > 100) drawings.clear();
        drawings.set(key, d);
        if (!gone) redraw(n => n + 1);
      }).catch(() => {});
    }, 150);
    return () => { gone = true; clearTimeout(wait); };
  }, [key]);
  return done ? <img className="chat-mermaid" src={done.src} width={done.width} alt={source} /> : <>{fallback}</>;
}
