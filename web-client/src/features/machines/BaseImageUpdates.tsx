// The base-image notice and chooser (BaseImageUpdateChooser.swift), for a
// server that has GET /base-image (baseImage.ts). The notice never blocks:
// a bar under the toolbar, "Choose…" or "Later".

import React, { useCallback, useState, useSyncExternalStore } from 'react';
import type { RemoteHost } from '../../core/remote/host';
import { Button, Sheet, Switch, cx, useMenu } from '../../ui/kit';
import { SF } from '../../ui/icons';
import { useRemote } from '../../app/store';
import { useHostCtx } from '../../app/hostContext';
import { baseImageWatch, chooserCount, chooserDetail, CHOOSER_NOTE, noticeDetail, noticeTitle, type BaseRow } from './baseImage';
import './baseImage.css';

export function useBaseImage(host: RemoteHost) {
  const w = baseImageWatch(host);
  useSyncExternalStore(useCallback(l => w.subscribe(l), [w]), () => w.version);
  return w;
}

export function BaseImageNotice() {
  const { host } = useHostCtx();
  const w = useBaseImage(host);
  // The chooser keeps what it opened with, even if the notice goes meanwhile
  // (answered on another client): its errors stay on show.
  const [choosing, setChoosing] = useState<{ current: string; rows: BaseRow[] } | null>(null);
  const n = w.notice();
  return (
    <>
      {n && !choosing && <NoticeBar current={n.current} count={n.rows.length} onLater={() => w.later()} onChoose={() => setChoosing(n)} />}
      {choosing && <BaseImageChooser host={host} current={choosing.current} rows={choosing.rows} onDone={() => setChoosing(null)} />}
    </>
  );
}

export function NoticeBar({ current, count, onLater, onChoose }: { current: string; count: number; onLater: () => void; onChoose: () => void }) {
  return (
    <div className="bi-notice" role="status">
      <SF name="square.stack.3d.up.fill" size={13} color="var(--accent)" />
      <span className="bi-notice-title">{noticeTitle(current)}</span>
      <span className="bi-notice-detail truncate">{noticeDetail(count)}</span>
      <span className="spacer" />
      <Button size="small" onClick={onLater}>Later</Button>
      <Button size="small" variant="prominent" onClick={onChoose}>Choose…</Button>
    </div>
  );
}

export function BaseImageChooser({ host, current, rows, onDone }: { host: RemoteHost; current: string; rows: BaseRow[]; onDone: () => void }) {
  const w = baseImageWatch(host);
  const openMenu = useMenu();
  const running = useRemote(host, s => (s.workspaces ?? []).filter(x => x.state === 'running' || x.state === 'booting').map(x => x.id.toLowerCase()).sort().join(',')) ?? '';
  const isRunning = (id: string) => running.split(',').includes(id);
  // As on the Mac, nothing is updated unless switched on.
  const [update, setUpdate] = useState<Record<string, boolean>>({});
  const [busy, setBusy] = useState(false);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [left, setLeft] = useState<BaseRow[]>(rows);
  const updating = left.filter(r => update[r.id]).length;
  const setAll = (v: boolean) => setUpdate(Object.fromEntries(left.map(r => [r.id, v])));

  const done = async () => {
    setBusy(true);
    const failed: Record<string, string> = {};
    for (const r of left) {
      const why = await w.choose(r.id, !!update[r.id]);
      if (why) failed[r.id] = why;
    }
    setBusy(false);
    // The answered ones leave; the others stay, saying why.
    if (!Object.keys(failed).length) { void w.refresh(); onDone(); return; }
    setErrors(failed);
    setLeft(l => l.filter(r => failed[r.id]));
  };

  return (
    <Sheet width={580} onClose={busy ? undefined : onDone}>
      <div className="bi-chooser">
        <div className="bi-head">
          <div className="bi-head-icon"><SF name="square.stack.3d.up.fill" size={22} color="#fff" /></div>
          <div>
            <div className="bi-head-title">A new base image is ready</div>
            <div className="bi-head-sub">Choose which workspaces move to base {current}.</div>
          </div>
        </div>
        <div className="bi-list" style={{ height: Math.min(Math.max(left.length, 1), 7) * 52 + Math.min(Math.max(left.length, 1), 7) - 1 }}>
          {left.map((r, i) => {
            const on = !!update[r.id];
            const live = isRunning(r.id);
            return (
              <React.Fragment key={r.id}>
                {i > 0 && <div className="bi-sep" />}
                <div className="bi-row">
                  <div className="bi-row-main" onClick={() => !busy && setUpdate(u => ({ ...u, [r.id]: !on }))}>
                    <div className={cx('bi-row-icon', on && 'on')}>
                      <SF name="shippingbox.fill" size={14} />
                      {live && <span className="bi-row-dot" />}
                    </div>
                    <div className="bi-row-text">
                      <div className="bi-row-name truncate">{r.name}</div>
                      <div className={cx('bi-row-detail truncate', errors[r.id] && 'error')}>
                        {errors[r.id] ?? chooserDetail(on, live, r.state === 'unknown')}
                      </div>
                    </div>
                  </div>
                  <Switch checked={on} disabled={busy} title="Update this workspace to the new base"
                          onChange={v => setUpdate(u => ({ ...u, [r.id]: v }))} />
                </div>
              </React.Fragment>
            );
          })}
        </div>
        <div className="bi-note">
          <SF name="info.circle" size={12} />
          <span>{CHOOSER_NOTE}</span>
        </div>
        <div className="bi-footer">
          <button className="bi-count" disabled={busy}
                  onClick={e => openMenu((e.currentTarget as HTMLElement).getBoundingClientRect(), [
                    { label: 'Update All', action: () => setAll(true) },
                    { label: 'Keep All', action: () => setAll(false) },
                  ])}>
            {chooserCount(updating, left.length)} <SF name="chevron.down" size={9} weight={600} />
          </button>
          <span className="spacer" />
          <Button size="large" disabled={busy} onClick={onDone}>Not Now</Button>
          <Button size="large" variant="prominent" disabled={busy} onClick={() => { void done(); }}>
            <span style={{ minWidth: 96, display: 'inline-block' }}>{busy ? 'Saving…' : updating === 0 ? 'Keep All & Continue' : 'Continue'}</span>
          </Button>
        </div>
      </div>
    </Sheet>
  );
}
