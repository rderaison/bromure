// Fusion — ProfileViews.swift `fusionSection` (+ fusionLocalLegRow,
// fusionJudgePickers). Which agents can be a leg comes from the workspace as
// launched: its own agents projected with the effective model settings (the
// host's Preferences › Models, this workspace's override resolved over them)
// and the host's sign-ins — `overlaidWithGlobalModels` + `fusionUsableProviders`.

import React, { useEffect } from 'react';
import { PopUp } from '../../../ui/kit';
import { SF } from '../../../ui/icons';
import { useEditor, type EditorCtxValue } from '../ctx';
import { TOOL_SYMBOL, val, type Tool } from '../model';
import { hostHasAgent } from '../../../core/remote/supports';
import { BetaBadge } from '../ui';
import {
  Check, NATIVE_PROVIDER, credential, effectiveSettings, isRedactedSecret, isUsable, modelRef, sourceOf,
  subscribedProviders, useLocalModels, useSubscriptions, displayName, type Agent, type Provider, type Settings,
} from './ModelsShared';

const LEGS: Tool[] = ['claude', 'codex', 'grok', 'kimi', 'omp', 'muse'];
const BACKEND_LABEL: Record<Tool, string> = {
  claude: 'Claude Code (Anthropic) — your session', codex: 'Codex (OpenAI)', grok: 'Grok (xAI)',
  kimi: 'Kimi Code (Moonshot AI)', omp: 'Oh My Pi', hermes: 'Hermes Agent', muse: 'Muse Code (Meta)',
};
const FUSION_OMP = new Set<Provider>(['anthropic', 'openai', 'xai']);
const SUPPORTS_SUB = new Set<Provider>(['anthropic', 'openai', 'xai', 'moonshot', 'nous']);

/** The tool's spec as the draft stores it (primary or an additional agent). */
function storedSpec(doc: any, t: Tool): { authMode: string; apiKey?: string; ompProvider?: string } | null {
  if (doc.tool === t) return { authMode: doc.authMode, apiKey: doc.apiKey, ompProvider: doc.ompProvider };
  return (val<any[]>(doc, 'additionalTools')).find(s => s.tool === t) ?? null;
}

/** Profile.hasUsableCredential(for:) on the overlaid (effective) profile. */
export function legUsable(doc: any, t: Tool, s: Settings, subscribed: Set<Provider>): boolean {
  if (t === 'hermes') return false;
  const hasProviders = s.providers.some(isUsable);
  const hasTiers = Object.keys(s.tiers).length > 0 || Object.values(s.agentTiers).some(x => x && Object.keys(x).length);
  let spec = storedSpec(doc, t);
  if (hasProviders || hasTiers || subscribed.size) {
    // overlaidWithGlobalModels: every agent is enabled for the launch copy.
    spec = spec ? { ...spec } : { authMode: 'token' };
    const agent = t as Agent;
    const ref = modelRef(s, agent);
    if (ref) {
      const src = sourceOf(ref);
      if (src.kind !== 'provider') return false;                 // local → not a cloud leg
      if (src.p === 'bedrock' && isUsable(credential(s, 'bedrock'))) return t === 'claude';
    }
    const p: Provider = t === 'omp' ? (spec.ompProvider as Provider ?? 'anthropic') : NATIVE_PROVIDER[agent]!;
    const cred = credential(s, p);
    const hasKey = !isRedactedSecret(cred?.apiKey);
    if (hasKey && !cred?.useSubscription) return t !== 'omp' || FUSION_OMP.has(p);
    if (SUPPORTS_SUB.has(p) && (cred?.useSubscription || subscribed.has(p))) return t !== 'omp';
    if (cred && isUsable(cred)) return false;                    // token mode, no key
  }
  if (!spec) return false;
  switch (spec.authMode) {
    case 'token': return (t !== 'omp' || FUSION_OMP.has((spec.ompProvider as Provider) ?? 'anthropic')) && !!(spec.apiKey ?? '').trim();
    case 'subscription': return t !== 'omp' && t !== 'muse';   // Muse: by API key only
    case 'bedrock': return t === 'claude' && isUsable(credential(s, 'bedrock'));
    default: return false;
  }
}

export function FusionPane() {
  const ctx = useEditor();
  const { doc, set, host } = ctx;
  const subs = useSubscriptions(host);
  const local = useLocalModels(host);
  const settings = effectiveSettings(ctx);
  const subscribed = subscribedProviders(subs);
  const offered = LEGS.filter(t => hostHasAgent(host.state, t, ctx.workspaceID));
  const usable = offered.filter(t => legUsable(doc, t, settings, subscribed));
  const legs: Tool[] = val(doc, 'fusionLegs');
  const localLeg: string | undefined = doc.fusionLocalLeg ?? undefined;
  const externalEngine = !!(doc.localEngineURL ?? '').trim();
  const localModels = local.installed;
  const configurable = usable.length + (localLeg ? 1 : 0) >= 2;

  // ensureFusionJudgeDefaults: a cloud judge defaults to the first usable agent.
  useEffect(() => {
    if (!val<boolean>(doc, 'fusionJudgeLocal') && doc.fusionJudgeProvider == null && usable[0]) set('fusionJudgeProvider', usable[0]);
  }, []); // eslint-disable-line react-hooks/exhaustive-deps

  return (
    <div className="fu-pane">
      <div className="fu-blurb">
        <div className="fu-blurb-head">
          {/* bolt.fill, drawn to the 1x render */}
          <svg className="fu-bolt" viewBox="0 0 11 17" width="11" height="17" aria-hidden><path d="M8.2 1 1 9.3h4L3.2 16l6.6-9H5.6Z" /></svg>
          <span className="fu-title">Fusion</span>
          <span className="fu-beta"><BetaBadge /></span>
        </div>
        <div className="mdl-caption">When engaged, Fusion answers each prompt with <b>multiple</b> models at once, has a judge model map where they agree, conflict, and each shine, then synthesizes a single best reply — delivered to Claude Code as if one model wrote it. Engage it per session from the ⚡ in the toolbar, shown while a machine's terminal tab is on screen.</div>
        <div className="mdl-caption">Fusion runs on the <b>Claude Code</b> session (it intercepts Claude's API). It needs at least two configured agents below.</div>
      </div>
      <div className="fu-rule" />
      <div className="fu-sub">Models to fuse</div>
      <div className="mdl-caption">Your Claude Code session is always one of the fused models; pick the others.</div>
      {offered.map(t => {
        const ok = usable.includes(t);
        return (
          <Check key={t} disabled={!ok} checked={ok && legs.includes(t)} className="fu-leg"
                 onChange={on => set('fusionLegs', on ? [...legs.filter(x => x !== t), t] : legs.filter(x => x !== t))}>
            <span className="fu-leg-label">
              {LEG_GLYPHS[t]
                ? <LegGlyph glyph={LEG_GLYPHS[t]!} color={ok ? 'var(--label)' : 'var(--label-secondary)'} />
                : <SF name={TOOL_SYMBOL[t]} size={14} color={ok ? 'var(--label)' : 'var(--label-secondary)'} />}
              <span className="fu-leg-name">{BACKEND_LABEL[t]}</span>
              {!ok && <span className="mdl-caption fu-why">{t === 'omp'
                ? '— needs an Anthropic, OpenAI or xAI API key for Oh My Pi (set it in Preferences › Models)'
                : '— no cloud credential (set one up in Preferences › Models)'}</span>}
            </span>
          </Check>
        );
      })}
      <LocalLegRow ctx={ctx} localModels={localModels} externalEngine={externalEngine} />
      {!configurable && (
        <div className="mdl-caption fu-warn">Pick at least two models to fuse — your Claude Code session counts as one, so add one more (a cloud agent or a local model).</div>
      )}
      <div className="fu-rule" />
      <div className="fu-sub">Judge</div>
      <div className="mdl-caption">The model that weighs the drafts and writes the final answer.</div>
      <JudgePickers ctx={ctx} usable={usable} localModels={localModels} externalEngine={externalEngine} />
    </div>
  );
}

// The legs' SF Symbols drawn to the Mac's 1x render, in row coordinates
// (x from the symbol's left, y from the checkbox's top); `adv` is where the
// title starts (the symbol's advance + the HStack's 6pt).
interface Glyph { adv: number; g: React.ReactNode }
const LEG_GLYPHS: Partial<Record<Tool, Glyph>> = {
  claude: { adv: 17, g: ( // sparkles
    <g fill="currentColor">
      <path d="M6 5.6C6.4 8.4 7.2 9.1 10.6 9.5 7.2 9.9 6.4 10.6 6 14.6 5.6 10.6 4.8 9.9.2 9.5 4.8 9.1 5.6 8.4 6 5.6Z" />
      <path d="M1.5 2.8C1.7 4.4 2 4.8 3.7 5 2 5.2 1.7 5.6 1.5 7.2 1.3 5.6 1 5.2-.7 5 1 4.8 1.3 4.4 1.5 2.8Z" />
      <path d="M4.5 0C4.6 1 4.8 1.3 5.8 1.5 4.8 1.7 4.6 2 4.5 3 4.4 2 4.2 1.7 3.2 1.5 4.2 1.3 4.4 1 4.5 0Z" />
    </g>) },
  codex: { adv: 22, g: ( // terminal.fill
    <path fill="currentColor" fillRule="evenodd" d="M2.6 2.3h9.8a2.4 2.4 0 0 1 2.4 2.4v6.6a2.4 2.4 0 0 1-2.4 2.4H2.6A2.4 2.4 0 0 1 .2 11.3V4.7a2.4 2.4 0 0 1 2.4-2.4Zm-.1 2.5-.5.5 1.5 1.4L2 8.1l.5.5 2-2Zm2.3 3.4v.8h3.1v-.8Z" />) },
  grok: { adv: 16, g: ( // bolt.fill
    <path fill="currentColor" d="M7.2 1 0 9.3h4L2.2 16l6.6-9H4.6Z" />) },
  kimi: { adv: 18, g: ( // moon.stars.fill
    <g fill="currentColor">
      <path d="M4.6 3.6a5.4 5.4 0 1 0 6.7 7.6A5.2 5.2 0 0 1 4.6 3.6Z" />
      <path d="M11 1.6c.1.9.3 1.1 1.1 1.2-.8.1-1 .3-1.1 1.2-.1-.9-.3-1.1-1.1-1.2.8-.1 1-.3 1.1-1.2ZM13 5.2c.1 1 .4 1.3 1.3 1.4-.9.1-1.2.4-1.3 1.4-.1-1-.4-1.3-1.3-1.4.9-.1 1.2-.4 1.3-1.4Z" />
    </g>) },
  omp: { adv: 20, g: ( // option
    <path fill="none" stroke="currentColor" strokeWidth="1" strokeLinecap="round" d="M.5 2.6h3.6l5.6 10.4h3.6M8.6 2.6h4.2" />) },
};
const CPU_GLYPH: Glyph = { adv: 20.5, g: (
  <g fill="none" stroke="currentColor" strokeWidth="1.1">
    <rect x="1.5" y="3.5" width="10" height="10" rx="1.8" />
    <rect x="4.5" y="6.5" width="4" height="4" rx=".6" />
    <path d="M4.5 1.8v1.7M6.5 1.8v1.7M8.5 1.8v1.7M4.5 13.5v1.7M6.5 13.5v1.7M8.5 13.5v1.7M-.2 6.5h1.7M-.2 8.5h1.7M-.2 10.5h1.7M11.5 6.5h1.7M11.5 8.5h1.7M11.5 10.5h1.7" />
  </g>) };

function LegGlyph({ glyph, color }: { glyph: Glyph; color: string }) {
  return (
    <span className="fu-glyph" style={{ width: glyph.adv - 6, color }}>
      <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden>{glyph.g}</svg>
    </span>
  );
}

function LocalLegRow({ ctx, localModels, externalEngine }: { ctx: EditorCtxValue; localModels: ReturnType<typeof useLocalModels>['installed']; externalEngine: boolean }) {
  const { doc, set } = ctx;
  if (!localModels.length && !externalEngine) {
    return (
      <div className="fu-localoff">
        <SF name="cpu" size={14} color="var(--label-secondary)" />
        <span className="secondary fu-leg-name">Local model</span>
        <span className="mdl-caption">— download one in Preferences › Models</span>
      </div>
    );
  }
  const leg: string | null = doc.fusionLocalLeg ?? null;
  return (
    <div className="fu-localrow">
      <Check checked={leg != null} className="fu-leg"
             onChange={on => set('fusionLocalLeg', on ? (leg ?? localModels[0]?.id ?? doc.activeModelID ?? '') : null)}>
        <span className="fu-leg-label"><LegGlyph glyph={CPU_GLYPH} color="var(--mint)" /><span className="fu-leg-name">Local model</span></span>
      </Check>
      {leg != null && <LocalChooser value={leg} onChange={v => set('fusionLocalLeg', v)} localModels={localModels} externalEngine={externalEngine} />}
    </div>
  );
}

/** fusionLocalModelChooser: installed models, or (custom engine) a typed id. */
function LocalChooser({ value, onChange, localModels, externalEngine }: {
  value: string; onChange: (v: string) => void; localModels: ReturnType<typeof useLocalModels>['installed']; externalEngine: boolean;
}) {
  if (externalEngine) {
    return <input className="field fu-idfield" spellCheck={false} placeholder="qwen3-coder:30b" value={value} onChange={e => onChange(e.target.value)} aria-label="Model id" />;
  }
  return <PopUp bordered className="fu-popup" value={value || localModels[0]?.id || ''} onChange={onChange}
                options={localModels.map(m => ({ value: m.id, label: displayName(m) }))} />;
}

function JudgePickers({ ctx, usable, localModels, externalEngine }: {
  ctx: EditorCtxValue; usable: Tool[]; localModels: ReturnType<typeof useLocalModels>['installed']; externalEngine: boolean;
}) {
  const { doc, set, update } = ctx;
  const judgeLocal = val<boolean>(doc, 'fusionJudgeLocal');
  const provider: string = judgeLocal ? 'local' : (doc.fusionJudgeProvider ?? usable[0] ?? '');
  const options = usable.map(t => ({ value: t as string, label: BACKEND_LABEL[t] }));
  if (localModels.length || externalEngine) options.push({ value: 'local', label: 'Local' });
  if (!options.some(o => o.value === provider)) options.unshift({ value: provider, label: provider ? (BACKEND_LABEL[provider as Tool] ?? provider) : '' });
  const disabled = !usable.length && !localModels.length && !externalEngine;
  const model: string = doc.fusionJudgeModel ?? '';
  return (
    <div className="fu-judge">
      <span className="mdl-body">Provider</span>
      <PopUp bordered disabled={disabled} className="fu-popup fu-provider" value={provider} options={options}
             onChange={tag => update(d => {
               if (tag === 'local') {
                 d.fusionJudgeLocal = true;
                 if (d.fusionJudgeModel == null) d.fusionJudgeModel = d.fusionLocalLeg ?? localModels[0]?.id ?? d.activeModelID ?? undefined;
               } else { d.fusionJudgeLocal = false; d.fusionJudgeProvider = tag; delete d.fusionJudgeModel; }
             })} />
      <span className="mdl-body">Model</span>
      {judgeLocal
        ? <LocalChooser value={model} onChange={v => set('fusionJudgeModel', v)} localModels={localModels} externalEngine={externalEngine} />
        : <PopUp bordered disabled={disabled} className="fu-popup fu-model" value={model}
                 onChange={v => set('fusionJudgeModel', v || undefined)}
                 options={[{ value: '', label: '(default)' }, ...(model ? [{ value: model, label: model }] : [])]} />}
    </div>
  );
}
