// A Linux server's guest pages (/state.guestLinks), asked about here as the
// Mac's fat client does (FatClientController.applyGuestLinks): the
// "Open a Page from the Workspace?" sheet, Cancel first and the default,
// "Open in Browser" enabled a second after the sheet is up, at most 3 asked
// about at once (one sheet on show, the others behind it). Each answer is
// told back (POST /guest-links/<id>/done) so the user's other clients drop
// it; a sheet comes down by itself only when another client handled it.

import React, { useEffect, useMemo, useState, useSyncExternalStore } from 'react';
import { createPortal } from 'react-dom';
import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import { Button } from '../../ui/kit';
import { SF } from '../../ui/icons';
import { openExternal } from '../../platform';
import { GUEST_LINK_TITLE, GuestLinkQueue, OPEN_DELAY_MS, guestLinkMessage, type GuestLink } from './gate';
import './guestlinks.css';

function useGuestLinkQueue(host: RemoteHost) {
  const q = useMemo(() => {
    const queue = new GuestLinkQueue(id => host.send('POST', `/guest-links/${seg(id)}/done`));
    const listeners = new Set<() => void>();
    let snapshot: readonly GuestLink[] = queue.open;
    const emit = () => { snapshot = queue.open; for (const l of [...listeners]) l(); };
    const apply = () => { if (queue.apply(host.state?.guestLinks, host.state?.guestLinksDone)) emit(); };
    return {
      apply,
      subscribe: (l: () => void) => { listeners.add(l); return () => { listeners.delete(l); }; },
      get: () => snapshot,
      answer: (id: string) => { if (queue.answer(id)) emit(); },
    };
  }, [host]);
  useEffect(() => { q.apply(); return host.onState(q.apply); }, [host, q]);
  return { links: useSyncExternalStore(q.subscribe, q.get), answer: q.answer };
}

export function GuestLinksHost({ host }: { host: RemoteHost }) {
  const { links, answer } = useGuestLinkQueue(host);
  const top = links[0];
  if (!top) return null;
  return <GuestLinkSheet key={top.id} link={top} onAnswer={open => {
    if (open) openExternal(top.url);
    answer(top.id);
  }} />;
}

export function GuestLinkSheet({ link, onAnswer }: { link: GuestLink; onAnswer: (open: boolean) => void }) {
  // A click meant for something else can't open it.
  const [armed, setArmed] = useState(false);
  useEffect(() => { const t = setTimeout(() => setArmed(true), OPEN_DELAY_MS); return () => clearTimeout(t); }, []);
  useEffect(() => {
    // Return and Escape both mean Cancel (the default button).
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Enter' && e.key !== 'Escape') return;
      e.preventDefault(); e.stopPropagation();
      onAnswer(false);
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [onAnswer]);
  return createPortal(
    <div className="sheet-backdrop gl-backdrop">
      <div className="sheet" style={{ width: 260 }} role="alertdialog" aria-label={GUEST_LINK_TITLE}>
        <div className="gl-alert">
          <div className="gl-alert-icon"><SF name="exclamationmark.triangle.fill" size={30} color="var(--orange)" /></div>
          <div className="gl-alert-title">{GUEST_LINK_TITLE}</div>
          <div className="gl-alert-msg selectable">{guestLinkMessage(link.url, link.workspace)}</div>
          <div className="gl-alert-buttons">
            <Button variant="prominent" autoFocus onClick={() => onAnswer(false)}>Cancel</Button>
            <Button disabled={!armed} onClick={() => onAnswer(true)}>Open in Browser</Button>
          </div>
        </div>
      </div>
    </div>, document.body);
}
