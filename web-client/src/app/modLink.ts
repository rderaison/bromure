// External links can name an existing connection only. No network addresses,
// credentials, command text, paths or refresh settings cross this boundary.
export interface ModRoute { base: string; session: string; id: string }
const target = /^#\/(host|peer)\/([A-Za-z0-9_-]{1,128})\/mod\/([A-Za-z0-9_-]{1,128})\/([A-Za-z0-9_-]{1,48})$/;
export function modRoute(hash: string): ModRoute | null {
  const m = target.exec(hash);
  return m ? {base: '#/'+m[1]+'/'+m[2], session:m[3], id:m[4]} : null;
}
export function modHash(hash: string, session: string, id: string) {
  const base = /^#\/(host|peer)\/[A-Za-z0-9_-]+/.exec(hash)?.[0];
  const route = base+'/mod/'+session+'/'+id;
  return modRoute(route) ? route : null;
}
const prefix = 'bromure-client://mod/';
export function externalMod(hash: string) {
  return modRoute(hash) ? prefix+hash.slice(2) : null;
}
export function dashboardHash(url: string) {
  const hash = '#/'+url.slice(prefix.length);
  return url.startsWith(prefix) && modRoute(hash) ? hash : null;
}
export function shortcut(hash: string, windows: boolean) {
  const url = externalMod(hash);
  if (!url) throw new Error('Invalid dashboard link');
  return windows ? '[InternetShortcut]\r\nURL='+url+'\r\n'
    : '[Desktop Entry]\nType=Link\nName=Bromure dashboard\nURL='+url+'\n';
}
