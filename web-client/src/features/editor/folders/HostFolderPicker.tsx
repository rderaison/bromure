// HostFolderPicker.swift: "Add folder…" in a remote editor — the server's
// folders, one level at a time, or a path typed in the field.

import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Button, Checkbox, Sheet, Spinner, cx } from '../../../ui/kit';
import { SF } from '../../../ui/icons';
import { composing } from '../../../ui/keys';
import {
  chosenFolder, folderErrorText, visibleFolders, isHidden, latestOnly,
  type HostFolderError, type HostFolderListing,
} from './hostFolders';
import './hostFolders.css';

export function HostFolderPicker({ hostName, list, onPick, onCancel, initial, bare }: {
  hostName: string;
  /** One level: the folder's listing, or a HostFolderError thrown. */
  list: (folder: string | null) => Promise<HostFolderListing>;
  onPick: (path: string) => void;
  onCancel: () => void;
  /** Already listed (screenshots). */
  initial?: HostFolderListing;
  /** Without the sheet around it (screenshots). */
  bare?: boolean;
}) {
  const [listing, setListing] = useState<HostFolderListing | null>(initial ?? null);
  const [error, setError] = useState<HostFolderError | null>(null);
  const [typed, setTyped] = useState(initial?.path ?? '');
  const [selection, setSelection] = useState<string | null>(null);
  const [showHidden, setShowHidden] = useState(false);
  const [loading, setLoading] = useState(false);
  // A slow answer never replaces a newer one.
  const asks = useRef(latestOnly()).current;

  const open = useCallback((folder: string | null) => {
    setLoading(true); setError(null); setSelection(null);
    if (folder != null) setTyped(folder);
    asks.run(() => list(folder ? folder : null), l => {
      setListing(l); setTyped(l.path); setLoading(false);
    }, (e: any) => {
      setError(e && typeof e.kind === 'string' ? e as HostFolderError : { kind: 'other', text: String(e?.message ?? e) });
      setLoading(false);
    });
  }, [list, asks]);

  useEffect(() => { if (!initial) open(null); return () => asks.cancel(); }, []); // eslint-disable-line react-hooks/exhaustive-deps

  const rows = visibleFolders(listing, showHidden);
  // Hiding the hidden folders drops a selection among them.
  useEffect(() => { if (selection && !rows.some(f => f.path === selection)) setSelection(null); }, [showHidden]); // eslint-disable-line react-hooks/exhaustive-deps
  const chosen = chosenFolder({ listing, error, loading, selection, typed });
  const add = () => { if (chosen) onPick(chosen); };

  let body: React.ReactNode;
  if (error) {
    body = (
      <div className="hf-message">
        <div>{folderErrorText(error, hostName)}</div>
        {error.kind !== 'unsupported' && <Button onClick={() => open(typed.trim() || null)}>Retry</Button>}
      </div>
    );
  } else if (loading || !listing) {
    body = <div className="hf-message"><Spinner size={14} /></div>;
  } else if (!rows.length) {
    body = <div className="hf-message">No folders here.</div>;
  } else {
    body = (
      <div className="hf-rows" role="listbox" aria-label={`Folders in ${listing.path}`}>
        {rows.map(f => (
          <div key={f.path} role="option" aria-selected={selection === f.path} tabIndex={-1}
               className={cx('hf-row', selection === f.path && 'selected', isHidden(f) && 'hidden')}
               onMouseDown={() => setSelection(f.path)} onDoubleClick={() => open(f.path)}>
            <SF name="folder" size={14} />
            <span className="hf-name">{f.name}</span>
          </div>
        ))}
      </div>
    );
  }

  return (
    <Frame bare={bare} onClose={onCancel}>
      <div className="hf-sheet"
           onKeyDown={e => {
             // Return opens the selected folder from the list (Finder's ⌘↓ is the Mac's; Return is the web's).
             if (e.key === 'Enter' && !composing(e) && (e.target as HTMLElement).closest('.hf-rows') && selection) { e.preventDefault(); open(selection); }
           }}>
        <div className="hf-title">Choose a folder on {hostName}</div>
        <div className="hf-bar">
          <button className="hf-tool" disabled={!listing?.parent} title="Enclosing folder" aria-label="Enclosing folder"
                  onClick={() => listing?.parent && open(listing.parent)}><SF name="chevron.up" size={13} /></button>
          <button className="hf-tool" title="Home folder" aria-label="Home folder" onClick={() => open(null)}><SF name="house" size={14} /></button>
          <input className="field hf-path" value={typed} placeholder="Folder path" spellCheck={false} autoComplete="off" autoCapitalize="off"
                 onChange={e => setTyped(e.target.value)}
                 onKeyDown={e => { if (e.key === 'Enter' && !composing(e)) { e.preventDefault(); e.stopPropagation(); open(typed.trim() || null); } }} />
        </div>
        <div className="hf-list">{body}</div>
        {listing?.truncated && !error && (
          <div className="hf-caption">Only the first {listing.folders.length} folders are shown. Type a path to open another.</div>
        )}
        <div className="hf-hidden"><Checkbox checked={showHidden} onChange={setShowHidden}>Show hidden folders</Checkbox></div>
        <div className="hf-foot">
          <span className="hf-chosen" title={chosen ?? undefined}>
            {chosen && <><span>{chosen.slice(0, chosen.lastIndexOf('/') + 1)}</span><span>{chosen.slice(chosen.lastIndexOf('/') + 1)}</span></>}
          </span>
          <Button onClick={onCancel}>Cancel</Button>
          <Button variant="prominent" disabled={!chosen} onClick={add}>Add</Button>
        </div>
      </div>
    </Frame>
  );
}

function Frame({ bare, onClose, children }: { bare?: boolean; onClose: () => void; children: React.ReactNode }) {
  return bare ? <div style={{ width: 520, height: 460 }}>{children}</div> : <Sheet width={520} height={460} onClose={onClose}>{children}</Sheet>;
}
