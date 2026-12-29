// Check the Work / Check Again / Skip the Check: POST /tasks/<id>/check.
// A refusal is said, not dropped; a host without the route says so once and
// loses the menu items.

import type { RemoteHost } from '../../core/remote/host';
import { seg } from '../../core/remote/host';
import { confirm } from './kanban';
import { checkAnswer, hostLacksChecks, CHECK_UNSUPPORTED } from './check';
import type { TaskSize } from './sizes';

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
 *  none; `size`: and go on with that size's model. A refusal is said. */
export function setBudget(host: RemoteHost, id: string, dollars: number | undefined, say: typeof confirm = confirm, size?: TaskSize) {
  const body = dollars == null ? {} : size ? { dollars, size } : { dollars };
  return post(host, `/tasks/${seg(id)}/budget`, body, 'The budget wasn’t changed', say);
}

/** POST /tasks/<id>/size: {size}, {model} (another source's, taskModel.ts)
 *  or {} (its agent's own); `sendBack`:
 *  and send a reviewed task back to the agent on it. */
export function setSize(host: RemoteHost, id: string, size: TaskSize | undefined, sendBack = false, say: typeof confirm = confirm, model?: string) {
  const body = { ...(model ? { model } : size ? { size } : {}), ...(sendBack ? { sendBack: true } : {}) };
  return post(host, `/tasks/${seg(id)}/size`, body, sendBack ? 'The task wasn’t sent back' : 'The model wasn’t changed', say);
}

async function post(host: RemoteHost, path: string, body: object, title: string, say: typeof confirm) {
  const refused = (why: string) => say({ title, message: why || undefined, buttons: [{ label: 'OK', role: 'cancel' as const }] });
  let r: any;
  try { r = await host.request('POST', path, body, { allowError: true }); }
  catch (e: any) { refused(e?.message ?? String(e)); return false; }
  finally { host.refreshSoon(); }
  if (r && typeof r === 'object' && (r.ok === false || typeof r.error === 'string')) { refused(typeof r.error === 'string' ? r.error : ''); return false; }
  return true;
}
