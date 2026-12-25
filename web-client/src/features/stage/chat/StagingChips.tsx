// A message's files on their way into its workspace (stageFiles.ts), above
// the composer that sent them: a chat's, a new session's.

import React, { useSyncExternalStore } from 'react';
import { SF } from '../../../ui/icons';
import type { UploadJob } from '../../../core/remote/uploadQueue';
import { percent, uploadTooltip } from '../../machines/uploadText';
import './chat.css';

/** A message's files on their way into the workspace: each with its bar;
 *  the stop ends them all and gives the words and files back. */
export function StagingChips({ jobs, onStop }: { jobs: UploadJob[]; onStop: () => void }) {
  return (
    <div className="chat-attachments chat-staging">
      {jobs.map(j => <StagingChip key={j.id} job={j} />)}
      <button className="chat-staging-stop" title="Stop copying and keep the message" onClick={onStop}>
        <SF name="stop.circle" size={13} /><span>Stop</span>
      </button>
    </div>
  );
}
function StagingChip({ job }: { job: UploadJob }) {
  const s = useSyncExternalStore(job.subscribe, job.snapshot);
  return (
    <div className="chat-attachment" title={`${job.name}: ${uploadTooltip(job, s)}`}>
      <span className="chat-attachment-ph">
        <SF name={s.phase === 'waiting' ? 'wifi.exclamationmark' : s.phase === 'queued' ? 'clock' : 'doc'} size={14}
            color={s.phase === 'waiting' ? 'var(--orange)' : undefined} />
      </span>
      <span className="chat-attachment-name">{job.name}</span>
      <span className="chat-staging-bar"><span style={{ width: `${percent(s)}%` }} /></span>
    </div>
  );
}
