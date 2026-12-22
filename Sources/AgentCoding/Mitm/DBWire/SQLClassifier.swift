import Foundation

/// Classifies the SQL an agent sends to a Postgres or MySQL server, for the
/// database Guardrails (`GuardrailsPolicy.Mode`) the wire proxy enforces.
///
/// The text is split into statements on `;` outside string literals, quoted
/// identifiers, comments and (Postgres) dollar-quoted bodies, and each
/// statement is classified by its leading keyword plus the data-changing
/// keywords it carries anywhere in its code (a `WITH … AS (DELETE …) SELECT`,
/// an `EXPLAIN ANALYZE UPDATE …`, a `SELECT … INTO new_table`). The most
/// dangerous statement decides. Anything not recognised as a read is a write:
/// the classifier errs toward asking.
///
/// What it can't see: the side effects of a function a `SELECT` calls. In
/// Read-only mode the proxy also makes the server enforce it (a read-only
/// session), which covers those; the other modes rely on the text.
public enum SQLClassifier {
    public enum Dialect: Sendable { case postgres, mysql }

    public struct Verdict: Equatable, Sendable {
        public var kind: GuardrailsConfig.AWSKind
        /// Short name of the operation that decided the kind ("delete", "drop", …).
        public var operation: String
        /// The text tries to switch the session's read-only mode off (or to
        /// reach a setting that does). Refused in Read-only mode, whatever `kind`.
        public var unlocksReadOnly: Bool
        /// The statement runs SQL the classifier can't see: dynamic SQL from
        /// a variable (`PREPARE p FROM @q`, `EXECUTE IMMEDIATE @q`, PL/pgSQL
        /// `EXECUTE format(…)`), or a stored procedure (`CALL`). Never a read,
        /// and refused in Block destructive, which can't vouch for it.
        public var opaque: Bool = false
        public static func == (a: Verdict, b: Verdict) -> Bool {
            a.kind == b.kind && a.operation == b.operation && a.unlocksReadOnly == b.unlocksReadOnly
                && a.opaque == b.opaque
        }
    }

    /// Classify a whole query string (one or more statements).
    public static func classify(_ sql: String, dialect: Dialect) -> Verdict {
        // Whether a backslash escapes a quote is session state the proxy
        // doesn't track (MySQL's NO_BACKSLASH_ESCAPES, Postgres's
        // standard_conforming_strings): a text that ends its strings
        // elsewhere under the other setting is judged both ways, and the
        // worse reading decides.
        // MySQL's ANSI_QUOTES, too: a name in double quotes takes no
        // backslash, so `"\"` ends there and what follows is code.
        // MySQL's versioned comments likewise: `/*!99999 … */` is code to one
        // server and a comment to an older one.
        classify(sql, dialect, inBody: false, depth: 0)
    }

    private static func classify(_ sql: String, _ dialect: Dialect, inBody: Bool, depth: Int) -> Verdict {
        var verdict: Verdict?
        var quoting: [(backslash: Bool, ansi: Bool)] = [(dialect == .mysql, false)]
        if sql.contains("\\") {
            // (Without backslashes both kinds of quotes end in the same place.)
            quoting = [(true, false), (false, false)]
            if dialect == .mysql, sql.contains("\"") { quoting.append((true, true)) }
        }
        for (backslash, ansi) in quoting {
            for versioned in dialect == .mysql && (sql.contains("/*!") || sql.contains("/*M!")) ? [true, false] : [true] {
                let v = classify(statements: split(sql, dialect: dialect, backslashEscapes: backslash,
                                                   versionedComments: versioned, ansiQuotes: ansi),
                                 dialect, inBody: inBody, depth: depth)
                verdict = verdict.map { merge($0, v) } ?? v
            }
        }
        return verdict!
    }

    /// The worse of two verdicts; flags from either.
    private static func merge(_ a: Verdict, _ b: Verdict) -> Verdict {
        var w = rank(b.kind) > rank(a.kind) ? b : a
        w.unlocksReadOnly = a.unlocksReadOnly || b.unlocksReadOnly
        w.opaque = a.opaque || b.opaque
        if w.opaque, w.kind == .read { w.kind = .otherWrite }
        return w
    }

    /// How deep code inside code (a DO block's `EXECUTE '…'`) is followed.
    private static let maxNesting = 4

    private static func classify(statements: [[String]], _ dialect: Dialect,
                                 inBody: Bool, depth: Int) -> Verdict {
        var worst = Verdict(kind: .read, operation: "empty", unlocksReadOnly: false)
        var first = true
        for words in statements where !words.isEmpty {
            var v = classify(words: words, dialect: dialect)
            for code in embeddedCode(words, dialect: dialect, inBody: inBody) {
                switch code {
                case .text(let body, let asBody):
                    if depth >= maxNesting {
                        v = merge(v, Verdict(kind: .otherWrite, operation: "nested code", unlocksReadOnly: false,
                                             opaque: true))
                    } else {
                        v = merge(v, classify(body, dialect, inBody: asBody, depth: depth + 1))
                    }
                case .hidden(let operation):
                    v = merge(v, Verdict(kind: .otherWrite, operation: operation, unlocksReadOnly: false,
                                         opaque: true))
                }
            }
            if first { worst = v } else { worst = merge(worst, v) }
            first = false
        }
        return worst
    }

    /// SQL a statement runs that its own words don't show.
    private enum EmbeddedCode {
        /// A literal that is executed: its text, and whether it is a
        /// procedural body (where `EXECUTE` is dynamic SQL).
        case text(String, asBody: Bool)
        /// Code that can't be seen at all (from a variable, a procedure).
        case hidden(String)
    }

    /// Postgres: words a statement can follow inside a body (PL/pgSQL
    /// `BEGIN … END`, `IF … THEN … ELSE`, loops, and SQL-standard `BEGIN
    /// ATOMIC`). After `;` a statement is the next one's lead.
    private static let pgStatementStarts: Set<String> = ["BEGIN", "ATOMIC", "THEN", "ELSE", "LOOP"]

    /// MySQL: words after which `CALL` is a name (a variable, a table, a column),
    /// not a procedure call. Anywhere else it is a call — trigger bodies
    /// (`FOR EACH ROW [FOLLOWS t] CALL p()`), handlers, events: failing
    /// closed, a name in an unusual place reads as a call.
    private static let callAsName: Set<String> = [
        "SET", "INTO", "UPDATE", "FROM", "JOIN", "TABLE", "SELECT", "WHERE", "AND", "OR",
        "BY", "ON", "AS", "DECLARE", "TRUNCATE", "DROP", "ALTER", "DESCRIBE", "DESC",
    ]

    /// Words after which a MySQL statement starts inside a stored program:
    /// compound statements, IF / CASE branches, loops, an event's `DO`, a
    /// trigger's `FOR EACH ROW`, MariaDB's `BEGIN NOT ATOMIC` (a compound
    /// statement outside any stored program).
    private static let mysqlBodyStarts: Set<String> = ["BEGIN", "ATOMIC", "THEN", "ELSE", "LOOP", "REPEAT", "DO", "ROW"]

    /// Whether the word at `i` of a MySQL statement is where a statement
    /// starts — so a PREPARE / EXECUTE there runs one. A routine, trigger or
    /// event definition is judged whole: a one-statement body follows its
    /// head with nothing to mark the start (`CREATE PROCEDURE p() PREPARE …`).
    private static func mysqlStatementStart(_ words: [String], at i: Int) -> Bool {
        if i == 0 { return true }
        if mysqlBodyStarts.contains(words[i - 1]) { return true }
        // FOR EACH ROW FOLLOWS|PRECEDES other_trigger <statement>
        if i >= 2, words[i - 2] == "FOLLOWS" || words[i - 2] == "PRECEDES" { return true }
        if words[0] == "CREATE" || words[0] == "ALTER",
           words.contains(where: { ["PROCEDURE", "FUNCTION", "TRIGGER", "EVENT"].contains($0) }) {
            return true
        }
        // DECLARE … HANDLER FOR <conditions> <statement>: the condition list
        // has no end marker the lexer keeps; failing closed, anything after it.
        if let h = words.firstIndex(of: "HANDLER"), h < i,
           let f = words[(h + 1)...].firstIndex(of: "FOR"), f < i {
            return true
        }
        return false
    }

    /// Whether a PL/pgSQL EXECUTE at `i` runs dynamic SQL: a statement of its
    /// own (`BEGIN`/`THEN`/`ELSE`/`LOOP`/a `;` before it), or the source of
    /// `RETURN QUERY EXECUTE`, `FOR r IN EXECUTE`, `OPEN c FOR EXECUTE`.
    private static func plpgsqlExecutePosition(_ words: [String], at i: Int) -> Bool {
        i == 0 || ["BEGIN", "THEN", "ELSE", "LOOP", "QUERY", "IN", "FOR"].contains(words[i - 1])
    }

    private static func embeddedCode(_ words: [String], dialect: Dialect, inBody: Bool) -> [EmbeddedCode] {
        /// The literal at `i`: adjacent literals concatenate (MySQL), and a
        /// charset introducer (`N'…'`, `_utf8mb4'…'`) is skipped.
        func literal(at start: Int) -> String? {
            var i = start
            if i < words.count, words[i] == "N" || words[i].hasPrefix("_"),
               i + 1 < words.count, words[i + 1].hasPrefix("'") { i += 1 }
            var text: String?
            while i < words.count, words[i].hasPrefix("'") {
                text = (text ?? "") + words[i].dropFirst()
                i += 1
            }
            return text
        }
        var out: [EmbeddedCode] = []
        let lead = words[0]
        for (i, w) in words.enumerated() where w == "CALL" {
            let call: Bool
            switch dialect {
            case .mysql:
                // CALL is reserved in MySQL: it is a name only after a word
                // that takes one; anywhere else, failing closed, a call.
                call = i == 0 || !callAsName.contains(words[i - 1])
            case .postgres:
                // CALL is non-reserved in Postgres (a column may be named
                // `call`): it is a call only where a statement starts.
                call = i == 0 || pgStatementStarts.contains(words[i - 1])
            }
            if call { out.append(.hidden("call")) }
        }
        switch dialect {
        case .mysql:
            // PREPARE name FROM '…' | @var ; EXECUTE IMMEDIATE '…' | @var
            // (MariaDB) — where a statement can start: PREPARE is a
            // non-reserved word, so `SELECT prepare FROM t` reads a column.
            for (i, w) in words.enumerated() where mysqlStatementStart(words, at: i) {
                var source: Int?
                if w == "PREPARE", let from = words[(i + 1)...].firstIndex(of: "FROM") { source = from + 1 }
                if w == "EXECUTE", i + 1 < words.count, words[i + 1] == "IMMEDIATE" { source = i + 2 }
                guard let source else { continue }
                if let text = literal(at: source) { out.append(.text(text, asBody: false)) }
                else { out.append(.hidden("dynamic SQL")) }
            }
        case .postgres:
            // DO [LANGUAGE x] '…' — the block is code. CREATE [OR REPLACE]
            // FUNCTION / PROCEDURE … AS '…' — the literals after AS are
            // (not a parameter's DEFAULT '…').
            if lead == "DO" {
                for w in words.dropFirst() where w.hasPrefix("'") {
                    out.append(.text(String(w.dropFirst()), asBody: true))
                }
            } else if lead == "CREATE", words.contains("FUNCTION") || words.contains("PROCEDURE"),
                      let asIndex = words.firstIndex(of: "AS") {
                for w in words[(asIndex + 1)...] where w.hasPrefix("'") {
                    out.append(.text(String(w.dropFirst()), asBody: true))
                }
            }
            // Inside a body, EXECUTE runs a string: a literal is read as
            // SQL, anything else (format(), a variable) can't be seen.
            // EXECUTE is non-reserved too: only where PL/pgSQL takes one.
            if inBody {
                for (i, w) in words.enumerated() where w == "EXECUTE" && plpgsqlExecutePosition(words, at: i) {
                    if let text = literal(at: i + 1) { out.append(.text(text, asBody: false)) }
                    else { out.append(.hidden("dynamic SQL")) }
                }
            }
        }
        return out
    }

    /// The reason a statement is refused under `mode`, nil if it may run.
    /// `.promptOnWrite` returns the reason too: the caller asks the user
    /// before deciding.
    public static func blockReason(_ v: Verdict, mode: GuardrailsPolicy.Mode, label: String) -> String? {
        switch mode {
        case .off:
            return nil
        case .readOnly:
            if v.unlocksReadOnly {
                return "\(label): switching the session out of read-only is blocked by Bromure Guardrails"
            }
            return v.kind == .read ? nil : "\(label) \(v.operation.uppercased()) blocked by Bromure Guardrails (read-only)"
        case .promptOnWrite:
            return v.kind == .read ? nil : "\(label) \(v.operation.uppercased()) blocked by Bromure Guardrails"
        case .destructive:
            if v.kind == .destructive {
                return "\(label) \(v.operation.uppercased()) blocked by Bromure Guardrails (destructive)"
            }
            if v.opaque {
                return "\(label) \(v.operation.uppercased()) blocked by Bromure Guardrails: what it runs can't be checked for deletes"
            }
            return nil
        }
    }

    // MARK: - Statement classification

    private static func rank(_ k: GuardrailsConfig.AWSKind) -> Int {
        switch k {
        case .read: return 0
        case .otherWrite: return 1
        case .destructive: return 2
        }
    }

    /// Leading keywords of statements that only read (or only steer the
    /// session or the transaction). Data-changing words inside them still
    /// make them writes.
    private static let readLeaders: Set<String> = [
        "SELECT", "WITH", "VALUES", "TABLE", "SHOW", "EXPLAIN", "DESCRIBE", "DESC",
        "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT", "RELEASE",
        "SET", "RESET", "USE", "DEALLOCATE", "DISCARD", "LISTEN", "UNLISTEN",
        "FETCH", "MOVE", "CLOSE", "DECLARE", "PREPARE", "HELP", "HANDLER",
    ]
    /// Words that delete data wherever they appear in a statement's code.
    private static let destructiveWords: Set<String> = ["DELETE", "TRUNCATE", "DROP"]
    /// Words that change data or schema wherever they appear. `REPLACE` is
    /// left out (it is also a string function in both dialects); it is a write
    /// only as a leading keyword.
    private static let writeWords: Set<String> = [
        "INSERT", "UPDATE", "MERGE", "CREATE", "ALTER", "GRANT", "REVOKE", "INTO",
        "COPY", "DO", "LOCK", "VACUUM", "REINDEX", "CLUSTER", "REFRESH",
        "COMMENT", "SECURITY", "IMPORT", "LOAD", "RENAME", "OPTIMIZE", "REPAIR",
        "INSTALL", "UNINSTALL", "FLUSH", "KILL", "PURGE", "CHECKPOINT", "NOTIFY",
    ]

    private static func classify(words: [String], dialect: Dialect) -> Verdict {
        let lead = words[0]
        let unlocks = unlocksReadOnly(words)
        if lead == "SET" || lead == "RESET" || lead == "BEGIN" || lead == "START" {
            // Session / transaction control. `SET x = (SELECT …)` is still a
            // read; a data-changing word inside one is not, and neither is a
            // server-wide setting (`SET GLOBAL read_only = OFF`).
            if lead == "SET", words.count > 1, ["GLOBAL", "PERSIST", "PERSIST_ONLY"].contains(words[1]) {
                return Verdict(kind: .otherWrite, operation: "set global", unlocksReadOnly: unlocks)
            }
            if let w = words.dropFirst().first(where: { destructiveWords.contains($0) }) {
                return Verdict(kind: .destructive, operation: w.lowercased(), unlocksReadOnly: unlocks)
            }
            return Verdict(kind: .read, operation: lead.lowercased(), unlocksReadOnly: unlocks)
        }
        if lead == "COPY" {
            // `COPY t TO STDOUT` / `COPY (SELECT …) TO STDOUT` reads; `COPY … FROM`
            // loads, and `TO 'file'` / `TO PROGRAM` writes on the server.
            if let to = words.lastIndex(of: "TO"), to + 1 < words.count, words[to + 1] == "STDOUT",
               !words.contains("STDIN") {
                let inner = Array(words[1..<to])
                if let w = inner.first(where: { destructiveWords.contains($0) }) {
                    return Verdict(kind: .destructive, operation: w.lowercased(), unlocksReadOnly: unlocks)
                }
                if let w = inner.first(where: { writeWords.contains($0) && $0 != "COPY" }) {
                    return Verdict(kind: .otherWrite, operation: w.lowercased(), unlocksReadOnly: unlocks)
                }
                return Verdict(kind: .read, operation: "copy to stdout", unlocksReadOnly: unlocks)
            }
            return Verdict(kind: .otherWrite, operation: "copy", unlocksReadOnly: unlocks)
        }
        if destructiveWords.contains(lead) {
            return Verdict(kind: .destructive, operation: lead.lowercased(), unlocksReadOnly: unlocks)
        }
        if lead == "ALTER" {
            if words.contains("DROP") || words.contains("TRUNCATE") {
                return Verdict(kind: .destructive, operation: "alter … drop", unlocksReadOnly: unlocks)
            }
            return Verdict(kind: .otherWrite, operation: "alter", unlocksReadOnly: unlocks)
        }
        if readLeaders.contains(lead) {
            let rest = words.dropFirst()
            if let w = rest.first(where: { destructiveWords.contains($0) }) {
                return Verdict(kind: .destructive, operation: w.lowercased(), unlocksReadOnly: unlocks)
            }
            if let w = rest.first(where: { writeWords.contains($0) }) {
                // `SELECT … FOR UPDATE` locks rows; `INSERT`/`UPDATE` in a CTE,
                // `INTO` (a new table, a server file): all writes.
                return Verdict(kind: .otherWrite, operation: w.lowercased(), unlocksReadOnly: unlocks)
            }
            return Verdict(kind: .read, operation: lead.lowercased(), unlocksReadOnly: unlocks)
        }
        // INSERT, UPDATE, CREATE, GRANT, EXECUTE (an unknown prepared
        // statement), CALL, DO, REPLACE, LOAD … and anything unrecognised.
        if let w = words.dropFirst().first(where: { destructiveWords.contains($0) }) {
            return Verdict(kind: .destructive, operation: w.lowercased(), unlocksReadOnly: unlocks)
        }
        return Verdict(kind: .otherWrite, operation: lead.lowercased(), unlocksReadOnly: unlocks)
    }

    /// Whether a statement can take the session out of read-only: an explicit
    /// `READ WRITE` transaction, or any reach for the settings behind it
    /// (`SET default_transaction_read_only`, `set_config('transaction_read_only', …)`,
    /// MySQL's `transaction_read_only` / `tx_read_only`). Settings are matched
    /// in identifiers and in string literals alike — `set_config` takes the
    /// name as a string. A name that can't be read (computed, a parameter,
    /// written with escapes) counts as one of them.
    private static func unlocksReadOnly(_ words: [String]) -> Bool {
        let setsSomething = words.first == "SET" || words.first == "RESET" || words.contains(where: isSetConfig)
        for (i, w) in words.enumerated() {
            if isSetConfig(w) {
                guard i + 1 < words.count, words[i + 1].hasPrefix("'"),
                      i + 2 >= words.count || words[i + 2] != unreadableName else { return true }
            }
            // U&"…": an identifier spelled with escapes.
            if setsSomething, w == "U", i + 1 < words.count, words[i + 1].hasPrefix("\"") { return true }
            if w == "READ", i + 1 < words.count, words[i + 1] == "WRITE" { return true }
            // Reading the setting (`SHOW`, `current_setting`, `@@…` in a
            // SELECT) is fine; changing it isn't.
            if setsSomething, w.contains("TRANSACTION_READ_ONLY") || w.contains("TX_READ_ONLY") { return true }
        }
        return false
    }

    private static func isSetConfig(_ word: String) -> Bool { word == "SET_CONFIG" || word == "\"SET_CONFIG" }
    /// The word after a `set_config` name that isn't one plain literal.
    private static let unreadableName = "|"

    // MARK: - Lexer

    /// Split `sql` into statements, each a list of its upper-cased code words.
    /// String literals contribute their contents as one word prefixed with a
    /// quote (so settings named in strings are still seen by
    /// `unlocksReadOnly`, but never count as keywords); quoted identifiers do
    /// the same with a double quote; comments contribute nothing. MySQL's
    /// executable comments (`/*! … */`; `/*+ … */` hints are plain comments)
    /// are code unless `versionedComments` is false.
    static func split(_ sql: String, dialect: Dialect, backslashEscapes: Bool? = nil,
                      versionedComments: Bool = true, ansiQuotes: Bool = false) -> [[String]] {
        let plainBackslash = backslashEscapes ?? (dialect == .mysql)
        let s = Array(sql.unicodeScalars)
        var out: [[String]] = []
        var cur: [String] = []
        var word = ""
        var i = 0
        let n = s.count
        func flushWord() {
            if !word.isEmpty { cur.append(word.uppercased()); word = "" }
        }
        func isWordChar(_ c: Unicode.Scalar) -> Bool {
            c == "_" || c == "$" || CharacterSet.alphanumerics.contains(c)
        }
        while i < n {
            let c = s[i]
            let next: Unicode.Scalar? = i + 1 < n ? s[i + 1] : nil
            // Comments.
            // MySQL needs whitespace (or the end) after `--`: `1--1` is
            // arithmetic there, and what follows is code.
            if c == "-", next == "-",
               dialect == .postgres || i + 2 >= n || s[i + 2].properties.isWhitespace || s[i + 2].value < 0x20 {
                flushWord()
                // A carriage return ends it too in Postgres.
                while i < n, s[i] != "\n", dialect == .mysql || s[i] != "\r" { i += 1 }
                continue
            }
            if dialect == .mysql, c == "#" {
                flushWord()
                while i < n, s[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", next == "*" {
                flushWord()
                if dialect == .mysql, versionedComments, i + 2 < n,
                   s[i + 2] == "!" || (s[i + 2] == "M" && i + 3 < n && s[i + 3] == "!") {
                    // Executable comment (MySQL `/*!`, MariaDB `/*M!`): its
                    // body is code. Skip the marker and the optional version
                    // number, drop the closing `*/`.
                    i += s[i + 2] == "!" ? 3 : 4
                    while i < n, ("0"..."9").contains(s[i]) { i += 1 }
                    continue
                }
                var depth = 1
                i += 2
                while i < n, depth > 0 {
                    if s[i] == "*", i + 1 < n, s[i + 1] == "/" { depth -= 1; i += 2; continue }
                    if dialect == .postgres, s[i] == "/", i + 1 < n, s[i + 1] == "*" { depth += 1; i += 2; continue }
                    i += 1
                }
                continue
            }
            if dialect == .mysql, c == "*", next == "/" {
                // The end of an executable comment.
                flushWord(); i += 2; continue
            }
            // String literals.
            if c == "'" || (dialect == .mysql && c == "\"" && !ansiQuotes) {
                flushWord()
                let quote = c
                // Postgres E'…' strings honour backslash escapes; plain
                // strings do per `plainBackslash` (MySQL by default,
                // Postgres with standard_conforming_strings off) — `classify`
                // reads a text with backslashes both ways.
                let prev = cur.last
                let backslash = plainBackslash || prev == "E"
                if dialect == .postgres, prev == "E" { cur.removeLast() }
                var lit = ""
                var escaped = false
                i += 1
                while i < n {
                    let d = s[i]
                    if backslash, d == "\\", i + 1 < n {
                        lit.unicodeScalars.append(s[i + 1]); i += 2; escaped = true; continue
                    }
                    if d == quote {
                        if i + 1 < n, s[i + 1] == quote { lit.unicodeScalars.append(d); i += 2; continue }
                        i += 1; break
                    }
                    lit.unicodeScalars.append(d); i += 1
                }
                cur.append("'" + lit.uppercased())
                if cur.count > 1, isSetConfig(cur[cur.count - 2]) {
                    var k = i
                    while k < n, s[k].properties.isWhitespace { k += 1 }
                    if escaped || k >= n || s[k] != "," { cur.append(unreadableName) }
                }
                continue
            }
            // Quoted identifiers: never keywords.
            if ((dialect == .postgres || ansiQuotes) && c == "\"") || (dialect == .mysql && c == "`") {
                flushWord()
                let quote = c
                var name = ""
                i += 1
                while i < n {
                    if s[i] == quote {
                        if i + 1 < n, s[i + 1] == quote { i += 2; continue }
                        i += 1; break
                    }
                    name.unicodeScalars.append(s[i]); i += 1
                }
                cur.append("\"" + name.uppercased())
                continue
            }
            // Postgres dollar quoting: $$…$$ or $tag$…$tag$ (a function or DO
            // body: its text is a string to the statement that carries it).
            if dialect == .postgres, c == "$", word.isEmpty {
                var j = i + 1
                var tag = ""
                while j < n, s[j] != "$", isWordChar(s[j]), !("0"..."9").contains(s[j]) || !tag.isEmpty {
                    tag.unicodeScalars.append(s[j]); j += 1
                }
                if j < n, s[j] == "$" {
                    let close = Array(("$" + tag + "$").unicodeScalars)
                    var k = j + 1
                    var body = ""
                    var closed = false
                    while k < n {
                        if s[k] == "$", k + close.count <= n, Array(s[k..<(k + close.count)]) == close {
                            k += close.count; closed = true; break
                        }
                        body.unicodeScalars.append(s[k]); k += 1
                    }
                    _ = closed
                    cur.append("'" + body.uppercased())
                    i = k
                    continue
                }
            }
            if c == ";" {
                flushWord()
                if !cur.isEmpty { out.append(cur); cur = [] }
                i += 1
                continue
            }
            if isWordChar(c) {
                word.unicodeScalars.append(c)
            } else {
                flushWord()
            }
            i += 1
        }
        flushWord()
        if !cur.isEmpty { out.append(cur) }
        // A statement's leading word must be a keyword: drop the leading
        // parentheses' contribution (none — punctuation makes no word) and
        // statements made only of literals.
        return out.map { stmt in
            guard let firstCode = stmt.firstIndex(where: { !$0.hasPrefix("'") && !$0.hasPrefix("\"") }) else { return [] }
            return Array(stmt[firstCode...])
        }
    }
}
