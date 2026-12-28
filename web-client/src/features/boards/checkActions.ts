// Check the Work / Check Again / Skip the Check: POST /tasks/<id>/check.
// A refusal is said, not dropped; a host without the route says so once and
// loses the menu items.

import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import { confirm } from './kanban';
import { checkAnswer, hostLacksChecks, CHECK_UNSUPPORTED } from './check';

export async function runCheck(host: RemoteHost, id: string, run: boolean, say: typeof confirm = confirm) {
  let r: unknown;
  try { r = await host.request('POST', `/tasks/${seg(id)}/check`, { run }, { allowError: true }); }
  catch (e: any) { say(refusal(run, e?.message ?? String(e))); return; }
  finally { host.refreshSoon(); }
  const a = checkAnswer(r);
  if (a.kind === 'unsupported') { hostLacksChecks(host); say(refusal(run, CHECK_UNSUPPORTED)); }
  else if (a.kind === 'refused') say(refusal(run, a.why));
}

const refusal = (run: boolean, why: string) => ({
  title: run ? 'The work wasn’t checked' : 'The check wasn’t skipped',
  message: why || undefined,
  buttons: [{ label: 'OK', role: 'cancel' as const }],
});
