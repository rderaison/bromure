// The trace detail header's address (TraceInspectorView's title row).

/** An HTTP record reads as its https:// URL. A database proxy record
 *  (Postgres, MySQL) carries the server's host and port and the SQL statement
 *  as its `path`, so it reads as `host:port  SQL` instead. */
export function traceTitleURL(rec: { host: string; port: number; path: string }): string {
  return rec.path === '' || rec.path.startsWith('/') ? `https://${rec.host}${rec.path}` : `${rec.host}:${rec.port}  ${rec.path}`;
}
