// The trace detail header's address (TraceInspectorView's title row,
// TraceRecord.titleAddress).

/** An HTTP record reads as its https:// URL. A database proxy record
 *  (Postgres, MySQL) carries the server's host and port and the SQL statement
 *  as its `path`, so it reads as `host:port  SQL` instead. Which one a record
 *  is comes from its `wire` field (the database protocol, set by the proxy),
 *  never from the path's text: a request to `/*` is still HTTP. A statement
 *  stored before the field existed comes back from the server as `sql`
 *  (TraceRecord.legacyStatementWire). */
export function traceTitleURL(rec: { host: string; port: number; path: string; wire?: string }): string {
  return rec.wire ? `${rec.host}:${rec.port}  ${rec.path}` : `https://${rec.host}${rec.path}`;
}
