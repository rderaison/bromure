// The coding board's sheets: the task editor (TaskEditorSheet), "Who picks
// this up?" (AssignTaskSheet), the assignee's question (TaskAnswerSheet) and
// the batch merge confirmation (BatchMergeSheet).

import React, { useEffect, useRef, useState } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import type { RemoteState } from '../../core/remote/types';
import { SF } from '../../ui/icons';
import { QuestionBubble } from '../../ui/QuestionBubble';
import { Button, Checkbox, Popover, Segmented, Sheet, Spinner, cx, useMenu, type MenuItem } from '../../ui/kit';
import { isMod } from '../../platform';
import { UpDownGlyph, ChevronDownGlyph, BranchGlyph, Switch2Glyph, PersonCircleFillGlyph, Grid2x2FillGlyph } from './glyphs';
import { type CodingTask, type Assignment, assignmentIcon, toolName, NEW_AGENT, SWITCHBOARD, type Choices, tasksOf, movedOn, rebaseDraft } from './model';
import { attachmentsOf, canChangeAttachments, checkAdd, errorText, formatSize, isUnsupported, probeAttachments, hostSaysAttachments,
         saveTaskWithFiles } from './attachments';
import { inlineAttachments } from '../stage/chat/stageFiles';
import { Markdown } from './Markdown';
import { TaskDate } from './TaskBoard';
import { PrimaryButton } from './kanban';
import { composing } from '../../ui/keys';
import { CHECK_EXPLANATION, choiceOf, onOff, stateChecks, workspaceDefaultLabel } from './check';
import { BUDGET_EDITOR_HELP, budgetChoices, budgetSave, dollarText, draftDollars, hostBudgets } from './budget';
import { setBudget, setSize } from './checkActions';
import { modelsOf, sizeSave } from './sizes';
import { LEAD_HELP, MODEL_HELP, groupsOf, isModelName, leadLabel, leadMenu, leadOf, modelMenu, offersModel, pickLabel, pickOf, routeText, type ModelGroup } from './taskModel';

// The assignee list lives with the board's model (pure, and tested there).
export type { Choices } from './model';
export { assigneeChoices } from './model';


/** A title from the first words of a description (AgentSession.title(fromMessage:)). */
function titleFrom(details: string) {
  const first = details.trim().split(/\r?\n/).find(l => l.trim())?.replace(/^[#>*\-+\s]+/, '').trim() ?? '';
  return first.length > 60 ? first.slice(0, 57).replace(/\s+\S*$/, '') + '…' : first;
}
const titled = (t: CodingTask): CodingTask => t.title.trim() ? t : { ...t, title: titleFrom(t.details) };

export function TaskEditorSheet({ host, st, task: initial, isNew, siblings, choices, onSave, onPlan, onDelete, onCancel }: {
  host: RemoteHost; st: RemoteState; task: CodingTask; isNew: boolean; siblings: CodingTask[]; choices: Choices;
  /** `saved`: the task and its files are already on the host; hand it over
   *  (assign / plan) without posting the document again. */
  onSave: (t: CodingTask, saved?: boolean) => void; onPlan: (t: CodingTask, saved?: boolean) => void;
  onDelete: (id: string) => void; onCancel: () => void;
}) {
  const [t, setT] = useState<CodingTask>(initial);
  // The card the draft is based on: the one the sheet opened, or the one it
  // was carried over to when the card moved on meanwhile (see commit).
  const [base, setBase] = useState<CodingTask>(initial);
  const [preview, setPreview] = useState(false);
  const [folderAnchor, setFolderAnchor] = useState<DOMRect | null>(null);
  const openMenu = useMenu();
  const titleRef = useRef<HTMLTextAreaElement>(null);
  useEffect(() => { if (isNew) titleRef.current?.focus(); }, [isNew]);
  // Attachments: the host's list (live from /state), files picked here and
  // not sent yet, and the host's files marked for removal. All of it is sent
  // on Save, before the task is assigned or planned.
  const live = tasksOf(st).find(x => x.id === initial.id);
  const hostFiles = attachmentsOf(live ?? initial);
  const [adding, setAdding] = useState<File[]>([]);
  const [removing, setRemoving] = useState<string[]>([]);
  const [fileErr, setFileErr] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [dropping, setDropping] = useState(false);
  /** The source whose model is being typed in. */
  const [typing, setTyping] = useState<{ group: ModelGroup; now: string; use: (model: string) => void } | null>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const [noFiles, setNoFiles] = useState(false);
  const probed = useAttachmentSupport(host, st, isNew ? undefined : initial.id);
  const supported = noFiles ? false : probed;
  const editable = canChangeAttachments(live ?? t);
  const kept = hostFiles.filter(a => !removing.includes(a.id));
  const showFiles = supported !== false || hostFiles.length > 0;
  const addFiles = (files: File[]) => {
    const why = checkAdd(kept.length + adding.length, files);
    if (why) { setFileErr(why); return; }
    setFileErr(null);
    setAdding(x => [...x, ...files]);
  };
  const onDrop = (e: React.DragEvent) => {
    if (!e.dataTransfer.types.includes('Files')) return;
    e.preventDefault(); setDropping(false);
    if (!editable || supported === false || busy) return;
    const items = Array.from(e.dataTransfer.items ?? []);
    if (items.some(i => (i as any).webkitGetAsEntry?.()?.isDirectory)) { setFileErr('Folders can\'t be attached: zip them first.'); return; }
    addFiles(Array.from(e.dataTransfer.files));
  };
  /** Save the task, then send its file changes, then hand over (assign/plan). */
  const commit = async (then: (t: CodingTask, saved?: boolean) => void) => {
    // Moved on while the sheet was open (started, say): this draft still has
    // the stage and assignment the card had then, and posting it would put
    // them back (Finding CWE-362). The user's edits are carried over to the
    // card as it is now, shown, and saved only when they save again: that
    // retry posts the current card, not the one the sheet opened.
    // Deleted meanwhile: posting the copy would bring it back.
    if (!isNew && !live && tasksOf(st).length) { setFileErr('This task was deleted while you edited it: nothing was saved.'); return; }
    if (!isNew && live && movedOn(base, live)) {
      setT(rebaseDraft(t, base, live)); setBase(live);
      const started = !canChangeAttachments(live);
      if (started) { setAdding([]); setRemoving([]); }
      setFileErr(started && (adding.length || removing.length)
        ? 'The task has started: its files can\'t change any more. Your file changes weren\'t sent; your title, description and approval choice are kept: save again to keep them.'
        : 'The task changed while you edited it. Your title, description and approval choice are carried over to it as it is now (other changes aren\'t); save again to keep them.');
      return;
    }
    // The budget: a new task's limit rides its first save; an existing
    // task's document never carries one (the host keeps what it has, a
    // limit another client set meanwhile included), and the user's change
    // goes to the budget route.
    // Its size likewise (a host without sizes gets neither).
    const plan = budgetSave(titled(t), base, isNew, hostBudgets(st));
    const sized = sizeSave(plan.doc, base, isNew, !!modelsOf(st.workspaces?.find(w => w.id === t.profileID)));
    const sendBudget = () => {
      if (plan.set) setBudget(host, t.id, plan.set.dollars);
      if (sized.set) setSize(host, t.id, sized.set.size, false, undefined, sized.set.model);
    };
    if (!adding.length && !removing.length) { then(sized.doc); sendBudget(); return; }
    // Started with the sheet open (and the card not refreshed yet): its
    // files can't change.
    if (!canChangeAttachments(live ?? t)) {
      setAdding([]); setRemoving([]);
      setFileErr('The task has started: its files can\'t change any more. Your file changes weren\'t sent; save again to keep the rest.');
      return;
    }
    setFileErr(null);
    try {
      setBusy('Saving…');
      const saved = sized.doc;
      await saveTaskWithFiles(host.request.bind(host), saved, live?.assignment, removing, adding, {
        removed: id => setRemoving(x => x.filter(y => y !== id)),
        added: f => setAdding(x => x.filter(y => y !== f)),
        progress: (f, sent) => setBusy(`Sending ${f.name}… ${formatSize(sent)} of ${formatSize(f.size)}`),
      });
      // The document went up before the files (the fields are locked while
      // they travel): only the hand-over is left. Posting the whole task
      // again would undo what another client did meanwhile, or bring back
      // a task it deleted (CWE-362).
      then(saved, true);
      sendBudget();
    } catch (e) {
      if (isUnsupported(e)) { setNoFiles(true); setAdding([]); setRemoving([]); }
      setFileErr(isUnsupported(e) ? 'This host can\'t take attachments: update Bromure on it first.' : errorText(e) || 'The files couldn\'t be sent.');
      host.refreshSoon();
    } finally { setBusy(null); }
  };
  const ws = st.workspaces ?? [];
  const profile = ws.find(w => w.id === t.profileID);
  const tools = (profile?.readyTools?.map(x => x.tool) ?? [profile?.tool ?? 'claude']).filter((x, i, a) => a.indexOf(x) === i);
  const canSave = !!profile && !!titled(t).title.trim();
  const decided = t.assignment && t.assignment.kind !== 'worktree' ? t.assignment : undefined;
  const set = (p: Partial<CodingTask>) => setT(x => ({ ...x, ...p }));

  useEffect(() => {
    const on = (e: KeyboardEvent) => { if (isMod(e) && e.key === 'Enter' && !composing(e) && canSave && !busy) { e.preventDefault(); commit(onSave); } };
    window.addEventListener('keydown', on);
    return () => window.removeEventListener('keydown', on);
  }, [t, base, live, canSave, onSave, busy, adding, removing]); // eslint-disable-line

  const chip = (icon: string, text: string, onClick: (e: React.MouseEvent) => void, opts?: { tint?: string; active?: boolean; disabled?: boolean; title?: string }) => (
    <button className={cx('bx-te-chip', opts?.active && 'active')} disabled={opts?.disabled} title={opts?.title}
            style={opts?.tint ? { ['--chip' as any]: opts.tint } : undefined} onClick={onClick}>
      <SF name={icon} size={11} weight={600} /><span className="truncate">{text}</span><ChevronDownGlyph size={6.5} weight={1.6} style={{ opacity: 0.6, margin: '0 1.5px 0 2.5px' }} />
    </button>
  );
  const assigneeMenu = (e: React.MouseEvent) => {
    const items: MenuItem[] = [
      { label: 'Unassigned — I\'ll start it', icon: 'tray', action: () => set({ assignment: undefined }) },
      { label: 'A new agent (in its own worktree)', icon: 'arrow.triangle.branch', action: () => set({ assignment: NEW_AGENT }) },
      { label: 'The Switchboard — it picks a session', icon: 'switch.2', action: () => set({ assignment: SWITCHBOARD }) },
    ];
    if (choices.sessions.length) {
      items.push({ separator: true }, { header: 'Sessions' });
      for (const s of choices.sessions) items.push({ label: s.label + (s.workspace ? '  ·  ' + s.workspace : ''), icon: 'person.crop.circle', action: () => set({ assignment: { kind: 'session', id: s.id, label: s.label }, ...(s.profileID ? { profileID: s.profileID } : {}) }) });
    }
    if (choices.rooms.length) {
      items.push({ separator: true }, { header: 'Rooms' });
      for (const r of choices.rooms) items.push({ label: '#' + r.name, icon: 'square.grid.2x2', action: () => set({ assignment: { kind: 'room', id: r.id, label: '#' + r.name } }) });
    }
    openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), items);
  };
  const finishLabel = (f?: string) => f === 'pullRequest' ? 'Open a pull request' : 'Merge into the branch';
  // "Workspace default (On)": the workspace's row says, resolved (its own
  // choice, else the host's app default). No row says: the host can't check.
  const checkDefaultLabel = workspaceDefaultLabel(choiceOf(profile?.taskCheck));
  const hostChecks = stateChecks(st);
  const budgets = hostBudgets(st);
  const budget = draftDollars(t);
  const budgetLabel = budget == null ? 'No limit' : dollarText(budget);
  const models = modelsOf(profile);
  const groups = groupsOf(profile);
  const picked = pickOf(t);
  const lead = leadOf(t);
  const checkWork = choiceOf(t.checkWork);

  return (
    <>
    <Sheet width={720} onClose={busy ? () => {} : onCancel}>
      <div className={cx('bx-te', dropping && 'drop', busy && 'busy')}
           onDragOver={e => { if (showFiles && editable && e.dataTransfer.types.includes('Files')) { e.preventDefault(); setDropping(true); } }}
           onDragLeave={e => { if (!e.currentTarget.contains(e.relatedTarget as Node)) setDropping(false); }}
           onDrop={onDrop}>
        <div className="bx-te-top">
          <span className="bx-te-kind"><SF name={isNew ? 'plus.circle.fill' : 'pencil.circle.fill'} size={13} />{isNew ? 'New Task' : 'Edit Task'}</span>
          <span className="spacer" />
          {!isNew && <TaskDate t={t} full />}
          {t.stage !== 'backlog' && <span className="bx-te-stage">{t.stage[0].toUpperCase() + t.stage.slice(1)}</span>}
        </div>
        <textarea ref={titleRef} className="bx-te-title" rows={1} value={t.title} readOnly={!!busy}
                  placeholder={!t.title && titled(t).title ? titled(t).title : 'What needs doing?'}
                  onChange={e => set({ title: e.target.value.replace(/\n/g, ' ') })} />
        <div className="bx-te-chips">
          {t.stage === 'backlog' && chip(t.assignment ? assignmentIcon(t.assignment) : 'person.crop.circle.badge.plus',
            t.assignment ? `Assigned to ${t.assignment.label}` : 'Unassigned', assigneeMenu, { tint: 'var(--indigo)', active: !!t.assignment, title: 'Who picks it up' })}
          <span className={cx('bx-te-chip-group', decided && 'decided')} title={decided ? `${decided.label} works in its own workspace and folder, with its own agent` : undefined}>
            {chip('macwindow', profile?.name ?? 'Workspace', e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(),
              ws.map(w => ({ label: w.name, action: () => set({ profileID: w.id, tool: (w.readyTools?.some(x => x.tool === t.tool) ? t.tool : w.tool) }) }))), { disabled: !!decided, title: 'Workspace' })}
            {chip('cpu', toolName(t.tool), e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(),
              tools.map(x => ({ label: toolName(x), action: () => set({ tool: x }) }))), { disabled: !!decided, title: 'Agent' })}
            {chip('folder', t.repoPath || '~', e => setFolderAnchor((e.currentTarget as HTMLElement).getBoundingClientRect()), { disabled: !!decided, title: 'Start the agent in — a folder inside the workspace' })}
          </span>
        </div>
        {t.lastError && !isNew && <div className="bx-te-error"><SF name="exclamationmark.triangle.fill" size={11} /><span>{t.lastError}</span></div>}
        <div className="bx-te-options">
          {!decided && (
            <span title="Make the folder and an empty git repository when they don't exist yet — tasks run on their own branch.">
              <Checkbox checked={!!t.initRepo} onChange={v => set({ initRepo: v ? true : undefined })}>Create folder &amp; git repo if needed</Checkbox>
            </span>
          )}
          <span className="bx-te-finish" title="What happens when you approve the task in Review: merged into the branch it came from, or opened as a pull request.">
            When a task is approved
            <button className="bx-te-menu" onClick={e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), [
              { label: `Workspace default (${finishLabel(profile?.taskFinish)})`, checked: !t.finish, action: () => set({ finish: undefined }) },
              { label: 'Merge into the branch', checked: t.finish === 'merge', action: () => set({ finish: 'merge' }) },
              { label: 'Open a pull request', checked: t.finish === 'pullRequest', action: () => set({ finish: 'pullRequest' }) },
            ])}>
              {t.finish ? finishLabel(t.finish) : `Workspace default (${finishLabel(profile?.taskFinish)})`}
              <UpDownGlyph />
            </button>
          </span>
          {hostChecks && <span className="bx-te-finish" title={CHECK_EXPLANATION}>
            Check finished tasks
            <button className="bx-te-menu" onClick={e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), [
              // Absent follows the workspace: the key goes, never a false.
              { label: checkDefaultLabel, checked: checkWork == null, action: () => set({ checkWork: undefined }) },
              { label: 'On', checked: checkWork === true, action: () => set({ checkWork: true }) },
              { label: 'Off', checked: checkWork === false, action: () => set({ checkWork: false }) },
            ])}>
              {checkWork == null ? checkDefaultLabel : onOff(checkWork)}
              <UpDownGlyph />
            </button>
          </span>}
          {models && offersModel(models, t.tool) && <span className="bx-te-finish" title={MODEL_HELP}>
            Model
            <button className="bx-te-menu" onClick={e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(),
              modelMenu(t.tool, models, groups, picked, p => set({ size: p.size, model: p.model }),
                (group, now) => setTyping({ group, now, use: model => set({ size: undefined, model }) })))}>
              {pickLabel(picked, t.tool, models)}
              <UpDownGlyph />
            </button>
          </span>}
          {models && groups && !decided && !t.parentTaskID && t.stage === 'backlog' && <span className="bx-te-finish" title={LEAD_HELP}>
            Plan with
            <button className="bx-te-menu" onClick={e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(),
              leadMenu(lead, tools, models, groups, toolName, l => set({ lead: l }),
                (tool, group, now) => setTyping({ group, now, use: model => set({ lead: { tool, model, ...(lead?.helpers != null ? { helpers: lead.helpers } : {}) } }) })))}>
              {leadLabel(lead, models, toolName)}
              <UpDownGlyph />
            </button>
          </span>}
          {budgets && <span className="bx-te-finish" title={BUDGET_EDITOR_HELP}>
            Budget
            <button className="bx-te-menu" onClick={e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), [
              { label: 'No limit', checked: budget == null, action: () => set({ budget: undefined }) },
              ...budgetChoices(budget).map(d => ({ label: dollarText(d), checked: budget === d,
                action: () => set({ budget: { ...((t.budget as object) ?? {}), dollars: d } }) })),
            ])}>
              {budgetLabel}
              <UpDownGlyph />
            </button>
          </span>}
        </div>
        <div className="bx-te-desc">
          <div className="bx-te-desc-head">
            <span>Description</span><span className="spacer" />
            <Segmented value={preview ? 'p' : 'w'} onChange={v => setPreview(v === 'p')} options={[{ value: 'w', label: 'Write' }, { value: 'p', label: 'Preview' }]} />
          </div>
          {preview ? <div className="bx-te-preview"><Markdown text={t.details} /></div>
            : <textarea className="bx-te-details" value={t.details} readOnly={!!busy} onChange={e => set({ details: e.target.value })}
                        placeholder="Describe the task — what's wrong, where, what done looks like. Markdown welcome." />}
        </div>
        {showFiles && (
          // The Mac's "Attached Files" card (TaskEditorSheet.attachmentsCard):
          // files drop anywhere on the sheet; this card lights up meanwhile.
          <div className={cx('bx-te-att', dropping && 'drop')}>
            <div className="bd-hrow">
              <span className="bx-te-att-head"><SF name="paperclip" size={11} weight={600} />Attached Files</span>
              <span className="spacer" />
              {editable && supported !== false && (
                <Button size="small" icon="plus" disabled={!!busy} onClick={() => fileInput.current?.click()}
                        title="Files copied into the workspace when the task starts — the agent is told where they are.">Attach Files…</Button>
              )}
              <input ref={fileInput} type="file" multiple hidden
                     onChange={e => { const fs = Array.from(e.target.files ?? []); e.target.value = ''; if (fs.length) addFiles(fs); }} />
            </div>
            {kept.length + adding.length === 0 && (
              <div className="bx-te-att-empty">{editable && supported !== false ? 'Drop files here to attach them.' : 'No files attached.'}</div>
            )}
            {kept.map(a => (
              <AttachmentRow key={a.id} name={a.name} size={a.size} isImage={a.isImage}
                             onRemove={editable && !busy ? () => setRemoving(x => [...x, a.id]) : undefined} />
            ))}
            {adding.map((f, i) => (
              <AttachmentRow key={'new' + i} name={f.name} size={f.size} isImage={f.type.startsWith('image/')}
                             onRemove={!busy ? () => setAdding(x => x.filter(y => y !== f)) : undefined} />
            ))}
            {busy && <div className="bx-te-files-busy"><Spinner /><span className="truncate">{busy}</span></div>}
            {fileErr && <div className="bx-te-att-refusal">{fileErr}</div>}
          </div>
        )}
        {!isNew && (t.mergeReport || t.deliverySummary || t.assigneeNote) && (
          <div className="bx-te-says">
            <div className="bx-te-says-head"><SF name="text.bubble" size={11.5} />{(t.assignment?.label ?? 'The agent')} says</div>
            <div className="bx-te-says-body"><Markdown compact text={String(t.mergeReport ?? t.deliverySummary ?? t.assigneeNote)} /></div>
          </div>
        )}
        {siblings.length > 0 && (
          <div className="bx-te-deps">
            <div className="bx-te-label">Depends on — phases that must finish first</div>
            <div className="bx-te-dep-row">
              {siblings.map(s => {
                const on = !!t.dependsOn?.includes(s.id);
                return (
                  <button key={s.id} className={cx('bx-te-dep', on && 'on', s.stage === 'done' && 'done')} onClick={() => {
                    let deps = (t.dependsOn ?? []).filter(x => x !== s.id);
                    if (!on) deps.push(s.id);
                    deps = deps.sort((a, b) => siblings.findIndex(x => x.id === a) - siblings.findIndex(x => x.id === b));
                    set({ dependsOn: deps.length ? deps : undefined });
                  }}>
                    <SF name={s.stage === 'done' ? 'checkmark.circle.fill' : on ? 'lock.fill' : 'circle'} size={11} />
                    <span className="truncate">{s.title}</span>
                  </button>
                );
              })}
            </div>
          </div>
        )}
        <div className="bx-te-footer">
          {!isNew && <Button size="large" destructive icon="trash" title="Remove Task" disabled={!!busy} onClick={() => onDelete(t.id)} />}
          <span className="bx-te-hint">
            {t.assignment ? (t.assignment.kind === 'worktree' ? 'A new agent picks it up from the queue and takes it to Review.' : `${t.assignment.label} picks it up on its own and takes it to Review.`)
              : 'Start it from the board, or Plan First to split it into phases.'}
          </span>
          <span className="spacer" />
          {t.stage === 'backlog' && !t.assignment && (
            <Button size="large" icon="list.number" disabled={!canSave || !!busy} onClick={() => commit(onPlan)}
                    title="Saves, then opens a visible planning session: the agent explores the repo (ask it things — it can see you) and files ordered phases with dependencies into the Plan column.">Plan First</Button>
          )}
          <Button size="large" disabled={!!busy} onClick={onCancel}>Cancel</Button>
          <PrimaryButton disabled={!canSave || !!busy} onClick={() => commit(onSave)} title="⌘↩"><span style={{ padding: '0 6px' }}>{isNew ? 'Add Task' : 'Save'}</span></PrimaryButton>
        </div>
      </div>
      {folderAnchor && (
        <Popover anchor={folderAnchor} onClose={() => setFolderAnchor(null)} width={380}>
          <div className="bx-te-folder">
            <div className="bx-te-label">Start the agent in — a folder inside the workspace</div>
            <input className="field mono" value={t.repoPath} placeholder="~/my-repo" onChange={e => set({ repoPath: e.target.value })} autoFocus />
            <div className="bx-te-label">Clone this repository first (optional)</div>
            <input className="field mono" value={String(t.cloneURL ?? '')} placeholder="https://github.com/org/repo.git"
                   title="Optional: clone this git repository into the folder above before the first start, using the workspace's git credentials. Skipped when the folder already holds a repository."
                   onChange={e => set({ cloneURL: e.target.value.trim() ? e.target.value : undefined })} />
            <Checkbox checked={!!t.initRepo} onChange={v => set({ initRepo: v ? true : undefined })}>Create folder &amp; git repo if needed</Checkbox>
          </div>
        </Popover>
      )}
    </Sheet>
    {typing && <TypedModelSheet group={typing.group} now={typing.now} onClose={() => setTyping(null)}
                                onUse={m => { typing.use(m); setTyping(null); }} />}
    </>
  );
}

/** One line, cut in the middle (`.truncationMode(.middle)`): the end of a
 *  file name — its extension — stays. */
function MiddleTruncated({ text, className }: { text: string; className?: string }) {
  const cut = Math.max(0, text.length - 10);
  return <span className={className} title={text}><span className="head">{text.slice(0, cut)}</span><span className="tail">{text.slice(cut)}</span></span>;
}

/** An attached file's row: photo / doc, the name, its size, remove. */
function AttachmentRow({ name, size, isImage, onRemove }: { name: string; size: number; isImage: boolean; onRemove?: () => void }) {
  return (
    <div className="bx-te-att-row">
      <span className="bx-te-att-icon"><SF name={isImage ? 'photo' : 'doc'} size={11} /></span>
      <MiddleTruncated className="bx-te-att-name" text={name} />
      <span className="bx-te-att-size">{formatSize(size)}</span>
      <span className="spacer" />
      {onRemove && <button className="bx-te-att-remove" title="Remove Attachment" aria-label={`Remove ${name}`} onClick={onRemove}>
        <span className="bx-te-att-disc"><SF name="xmark" size={7.5} weight={700} /></span></button>}
    </div>
  );
}

/** Whether the host takes attachments: yes when /state says so
 *  (`taskAttachments`) or a task carries some; otherwise (a host from between
 *  the two) asked once per host with a task it has (see probeAttachments). */
const support = new WeakMap<RemoteHost, Promise<boolean | undefined>>();
function useAttachmentSupport(host: RemoteHost, st: RemoteState, taskID?: string): boolean | undefined {
  const all = tasksOf(st);
  const seen = hostSaysAttachments(st);
  const probeID = taskID ?? all[0]?.id;
  const [known, setKnown] = useState<boolean | undefined>(seen || undefined);
  useEffect(() => {
    if (seen || !probeID) return;
    let p = support.get(host);
    if (!p) { p = probeAttachments(host.request.bind(host), probeID); support.set(host, p); }
    let live = true;
    p.then(v => { if (live) setKnown(v); if (v === undefined) support.delete(host); });
    return () => { live = false; };
  }, [host, seen, probeID]);
  return seen ? true : known;
}

/** The assign sheet's row symbols, drawn to the Mac's measured ink (16 pt SF). */
function rowGlyph(icon: string) {
  switch (icon) {
    case 'arrow.triangle.branch': return <BranchGlyph size={16.3} style={{ marginTop: -3 }} />;
    case 'switch.2': return <Switch2Glyph size={15} style={{ marginTop: -2 }} />;
    case 'person.crop.circle.fill': return <PersonCircleFillGlyph size={17.3} style={{ marginTop: 1 }} />;
    case 'square.grid.2x2.fill': return <Grid2x2FillGlyph size={16} />;
    default: return <SF name={icon} size={16} />;
  }
}

export function AssignTaskSheet({ task, choices, finishWithPR, setFinishWithPR, onPick, onCancel }: {
  task: CodingTask; choices: Choices; finishWithPR: boolean; setFinishWithPR: (v: boolean) => void;
  onPick: (a: Assignment | null) => void; onCancel: () => void;
}) {
  const [query, setQuery] = useState('');
  const q = query.trim().toLowerCase().replace(/^[@#]+|[@#]+$/g, '');
  const sessions = q ? choices.sessions.filter(s => s.label.toLowerCase().includes(q) || s.workspace.toLowerCase().includes(q)) : choices.sessions;
  const rooms = q ? choices.rooms.filter(r => r.name.toLowerCase().includes(q)) : choices.rooms;
  const a = task.assignment;
  const row = (icon: string, tint: string, title: string, sub: string, selected: boolean, pick: () => void) => (
    <button className={cx('bx-as-row', selected && 'selected')} onClick={pick}>
      <span className="bx-as-icon" style={{ color: tint }}>{rowGlyph(icon)}</span>
      <span className="bx-as-text"><span className="bx-as-title truncate">{title}</span>{sub && <span className="bx-as-sub truncate">{sub}</span>}</span>
      {selected && <SF name="checkmark" size={13} color="var(--accent)" />}
    </button>
  );
  return (
    <Sheet width={440} height={480} onClose={onCancel}>
      <div className="bx-as">
        <div className="bx-as-head">
          <div className="bx-as-h1">Who picks this up?</div>
          <div className="bx-as-h2 truncate">{task.title}</div>
        </div>
        <div className="bx-as-search">
          <SF name="magnifyingglass" size={13} color="var(--label-secondary)" />
          <input autoFocus value={query} placeholder="@nickname or #room" onChange={e => setQuery(e.target.value)}
                 onKeyDown={e => {
                   if (e.key !== 'Enter') return;
                   if (sessions[0]) onPick({ kind: 'session', id: sessions[0].id, label: sessions[0].label });
                   else if (rooms[0]) onPick({ kind: 'room', id: rooms[0].id, label: '#' + rooms[0].name });
                 }} />
        </div>
        <div className="bx-as-list">
          {!q && row('arrow.triangle.branch', 'var(--blue)', 'A new agent', 'In its own fresh worktree — queued with the other new-agent tasks', a?.kind === 'worktree', () => onPick(NEW_AGENT))}
          {(!q || 'switchboard'.startsWith(q)) && row('switch.2', 'var(--orange)', '@switchboard', "The app's Switchboard picks the session best placed for it", a?.kind === 'switchboard', () => onPick(SWITCHBOARD))}
          {sessions.length > 0 && <div className="bx-as-section">Sessions</div>}
          {sessions.map(s => <React.Fragment key={s.id}>{row('person.crop.circle.fill', 'var(--indigo)', s.label, [s.workspace, s.busy ? 'busy — it takes this after its current work' : ''].filter(Boolean).join(' · '),
            a?.kind === 'session' && a.id === s.id, () => onPick({ kind: 'session', id: s.id, label: s.label }))}</React.Fragment>)}
          {rooms.length > 0 && <div className="bx-as-section">Rooms</div>}
          {rooms.map(r => <React.Fragment key={r.id}>{row('square.grid.2x2.fill', 'var(--teal)', '#' + r.name, "The room's Switchboard picks a member",
            a?.kind === 'room' && a.id === r.id, () => onPick({ kind: 'room', id: r.id, label: '#' + r.name }))}</React.Fragment>)}
          {!sessions.length && !rooms.length && q && <div className="bx-as-empty">No session or room matches.</div>}
          {!choices.sessions.length && !q && <div className="bx-as-empty small">No sessions yet — start one, give it a @nickname, and it can take tasks from the board.</div>}
        </div>
        <div className="bx-as-foot">
          <span title="Off: the session or room hands its branch back for your review, and lands it once you approve. On: it pushes and opens a pull request before the task moves to Review.">
            <Checkbox checked={finishWithPR} onChange={setFinishWithPR}><span style={{ fontSize: 11.5 }}>Open a pull request at delivery (skips review)</span></Checkbox>
          </span>
          <span className="spacer" />
          {a && <Button onClick={() => onPick(null)}>Unassign</Button>}
          <span className="spacer" />
          <Button onClick={onCancel}>Cancel</Button>
        </div>
      </div>
    </Sheet>
  );
}

/** Read only when the answer goes, a slice at a time (inlineAttachments). */
interface Dropped { name: string; file: File; isImage: boolean; size: number; url?: string }
const ANSWER_LIMIT = 11 * 1024 * 1024;

export function TaskAnswerSheet({ host, task, onClose }: { host: RemoteHost; task: CodingTask; onClose: () => void }) {
  const [reply, setReply] = useState('');
  const [askID] = useState(task.pendingAskID);
  const [edited, setEdited] = useState(false);
  const [files, setFiles] = useState<Dropped[]>([]);
  const [sending, setSending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [over, setOver] = useState(false);
  const stale = !edited && askID !== task.pendingAskID;
  const total = files.reduce((n, f) => n + f.size, 0);
  const overLimit = total > ANSWER_LIMIT;
  const canSend = (!!reply.trim() || files.length > 0) && !stale && !sending && !overLimit;
  const send = async () => {
    if (!canSend) return;
    setSending(true); setError(null);
    const body: any = { text: reply.trim() };
    if (task.pendingAskID) body.ask = task.pendingAskID;
    try {
      if (files.length) {
        try { body.attachments = await inlineAttachments(files.map(f => f.file)); }
        catch { setError("A file couldn't be read (moved or deleted since it was added?). Remove it and send again."); setSending(false); return; }
      }
      const r = await host.request('POST', `/tasks/${seg(task.id)}/answer`, body, { timeoutMs: 180_000 } as any);
      if (r?.ok === true) { onClose(); return; }
      setError(r?.error ?? task.lastError ?? "The answer couldn't be sent.");
    } catch (e: any) { setError(e?.message ?? "The answer couldn't be sent."); }
    setSending(false);
  };
  const addFiles = (list: FileList) => {
    const out: Dropped[] = Array.from(list).map(f => {
      const isImage = f.type.startsWith('image/');
      return { name: f.name, file: f, isImage, size: f.size, url: isImage ? URL.createObjectURL(f) : undefined };
    });
    setFiles(x => [...x, ...out]);
  };
  return (
    <Sheet width={640} height={560} onClose={onClose}>
      <div className={cx('bx-ans', over && 'drop')} onDragOver={e => { e.preventDefault(); setOver(true); }} onDragLeave={() => setOver(false)}
           onDrop={e => { e.preventDefault(); setOver(false); if (e.dataTransfer.files.length) addFiles(e.dataTransfer.files); }}
           onKeyDown={e => { if (isMod(e as any) && e.key === 'Enter' && !composing(e)) { e.preventDefault(); send(); } }}>
        <div>
          <div className="bx-as-h1"><QuestionBubble size={16} /> {task.assignment?.label ?? 'The agent'} asks</div>
          <div className="bx-as-h2 l2">{task.title}</div>
        </div>
        <div className="bx-ans-q"><Markdown text={task.pendingQuestion ?? ''} /></div>
        <div className="bd-stack" style={{ gap: 6 }}>
          <div className="bx-te-label" style={{ fontSize: 12 }}>Your answer</div>
          <textarea className="bx-ans-input" autoFocus value={reply} onChange={e => { setReply(e.target.value); setEdited(true); }} />
          {files.length === 0 ? <div className="bx-ans-hint"><SF name="paperclip" size={11} /> Drop files here to send them with your answer</div>
            : <AttachmentChips files={files} onRemove={i => setFiles(x => x.filter((_, j) => j !== i))} />}
          {overLimit && <div className="bx-ans-err"><SF name="exclamationmark.circle.fill" size={11} /> Too large to send from here: up to 11 MB of files.</div>}
          {stale ? <div className="bx-ans-err" style={{ color: 'var(--orange)' }}><SF name="exclamationmark.triangle.fill" size={11} /> The agent asked a new question since you wrote this. Change your answer to send it.</div>
            : error && <div className="bx-ans-err"><SF name="exclamationmark.circle.fill" size={11} /> {error}</div>}
        </div>
        <div className="bd-hrow" style={{ gap: 8 }}>
          <span className="tertiary" style={{ fontSize: 11 }}>⌘↩ to send</span>
          <span className="spacer" />
          {sending && <Spinner />}
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="prominent" disabled={!canSend} onClick={send}>Send</Button>
        </div>
      </div>
    </Sheet>
  );
}

/** The files staged with an answer, as thumbnails with a remove badge
 *  (PendingAttachmentChips: 84×64, radius 8, a doc.text placeholder). */
function AttachmentChips({ files, onRemove }: { files: Dropped[]; onRemove: (i: number) => void }) {
  return (
    <div className="bx-ans-chips">
      {files.map((f, i) => (
        <div key={i} className="bx-ans-chip" title={f.name}>
          {f.url ? <img src={f.url} alt="" />
            : <div className="bx-ans-chip-ph"><SF name="doc.text" size={18} /><span>{f.name}</span></div>}
          <button className="bx-ans-chip-x" title="Remove attachment" onClick={() => onRemove(i)}><SF name="xmark" size={7.5} weight={700} /></button>
        </div>
      ))}
    </div>
  );
}

export function BatchMergeSheet({ titles, targets, agentName, onCancel, onConfirm }: {
  titles: string[]; targets: string[]; agentName: string; onCancel: () => void; onConfirm: (push: boolean) => void;
}) {
  return (
    <Sheet width={460} onClose={onCancel}>
      <div className="bx-bm">
        <div className="bx-bm-title">Merge {titles.length} tasks?</div>
        <div className="bx-bm-text">Into {targets.join(', ')}. Bromure merges each one directly when it can; the others go to one agent — {agentName} — which merges them all, fixes conflicts and runs the tests once. Afterwards the branches are removed and the sessions archived.</div>
        <div className="bx-bm-list">{titles.map((t, i) => <div key={i}>• {t}</div>)}</div>
        <div className="bd-hrow" style={{ gap: 8, justifyContent: 'flex-end', flexWrap: 'wrap' }}>
          <Button onClick={onCancel}>Cancel</Button>
          <Button variant="prominent" onClick={() => onConfirm(false)}>Merge</Button>
          <Button onClick={() => onConfirm(true)}>Merge &amp; Push</Button>
        </div>
      </div>
    </Sheet>
  );
}

/** TypedTaskModel: a model's name the menu doesn't have. */
export function TypedModelSheet({ group, now, onUse, onClose }: { group: ModelGroup; now: string; onUse: (model: string) => void; onClose: () => void }) {
  const [name, setName] = useState(now);
  const ok = isModelName(name.trim());
  const use = () => { if (ok) onUse(routeText({ place: group.place, model: name.trim() })); };
  return (
    <Sheet width={380} onClose={onClose}>
      <div className="bx-typed-model">
        <b>{group.name}</b>
        <span>The model's name, exactly as its source spells it.</span>
        <input autoFocus spellCheck={false} aria-label="Model" value={name} onChange={e => setName(e.target.value)}
               onKeyDown={e => { if (e.key === 'Enter' && !composing(e)) use(); }} />
        <div className="bd-hrow"><span className="spacer" />
          <Button onClick={onClose}>Cancel</Button><Button variant="prominent" disabled={!ok} onClick={use}>Use</Button></div>
      </div>
    </Sheet>
  );
}
