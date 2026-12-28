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

/** POST /tasks/<id>/budget: {dollars} to set (or raise) the limit, {} for
 *  none. A refusal is said. */
export async function setBudget(host: RemoteHost, id: string, dollars: number | undefined, say: typeof confirm = confirm) {
  let r: any;
  try { r = await host.request('POST', `/tasks/${seg(id)}/budget`, dollars == null ? {} : { dollars }, { allowError: true }); }
  catch (e: any) { say(budgetRefusal(e?.message ?? String(e))); return false; }
  finally { host.refreshSoon(); }
  if (r && typeof r === 'object' && (r.ok === false || typeof r.error === 'string')) { say(budgetRefusal(typeof r.error === 'string' ? r.error : '')); return false; }
  return true;
}

const budgetRefusal = (why: string) => ({
  title: 'The budget wasn’t changed', message: why || undefined, buttons: [{ label: 'OK', role: 'cancel' as const }],
});
