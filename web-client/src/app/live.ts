// The connections this client has open now, one per server (store.ts's
// connectionFor fills it). Its own module: a feature can list them without
// loading the app's prompts and saved hosts.

import type { RemoteHost } from '../core/remote/host';

export const live = new Map<string, RemoteHost>();

export function liveConnections(): RemoteHost[] { return [...live.values()]; }
