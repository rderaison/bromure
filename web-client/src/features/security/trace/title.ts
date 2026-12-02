// The trace detail header's address (TraceInspectorView's title row).

/** An HTTP record reads as its https:// URL. A database proxy record
 *  (Postgres, MySQL) carries the server's host and port and the SQL statement
 *  as its `path`, so it reads as `host:port  SQL` instead. */
export function traceTitleURL(rec: { host: string; port: number; path: string }): string {
  const http = rec.path === '' || (rec.path.startsWith('/') && !rec.path.startsWith('/*'));   // SQL may open with a /* comment */
  return http ? `https://${rec.host}${rec.path}` : `${rec.host}:${rec.port}  ${rec.path}`;
}
