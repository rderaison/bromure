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
        public static func == (a: Verdict, b: Verdict) -> Bool {
            a.kind == b.kind && a.operation == b.operation && a.unlocksReadOnly == b.unlocksReadOnly
        }
    }

    /// Classify a whole query string (one or more statements).
    public static func classify(_ sql: String, dialect: Dialect) -> Verdict {
        // Whether a backslash escapes a quote is session state the proxy
        // doesn't track (MySQL's NO_BACKSLASH_ESCAPES, Postgres's
        // standard_conforming_strings): a text that ends its strings
        // elsewhere under the other setting is judged both ways, and the
        // worse reading decides.
        let primary = classify(statements: split(sql, dialect: dialect, backslashEscapes: dialect == .mysql), dialect)
        guard sql.contains("\\") else { return primary }
        let other = classify(statements: split(sql, dialect: dialect, backslashEscapes: dialect != .mysql), dialect)
        var worst = rank(other.kind) > rank(primary.kind) ? other : primary
        worst.unlocksReadOnly = primary.unlocksReadOnly || other.unlocksReadOnly
        return worst
    }

    private static func classify(statements: [[String]], _ dialect: Dialect) -> Verdict {
        var worst = Verdict(kind: .read, operation: "empty", unlocksReadOnly: false)
        var first = true
        for words in statements where !words.isEmpty {
            let v = classify(words: words, dialect: dialect)
            if first || rank(v.kind) > rank(worst.kind) {
                worst = Verdict(kind: v.kind, operation: v.operation,
                                unlocksReadOnly: worst.unlocksReadOnly || v.unlocksReadOnly)
            } else if v.unlocksReadOnly {
                worst.unlocksReadOnly = true
            }
            first = false
        }
        return worst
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
            return v.kind == .destructive
                ? "\(label) \(v.operation.uppercased()) blocked by Bromure Guardrails (destructive)" : nil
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
        "COPY", "CALL", "DO", "LOCK", "VACUUM", "REINDEX", "CLUSTER", "REFRESH",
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
    /// name as a string.
    private static func unlocksReadOnly(_ words: [String]) -> Bool {
        let setsSomething = words.first == "SET" || words.first == "RESET" || words.contains("SET_CONFIG")
        for (i, w) in words.enumerated() {
            if w == "READ", i + 1 < words.count, words[i + 1] == "WRITE" { return true }
            // Reading the setting (`SHOW`, `current_setting`, `@@…` in a
            // SELECT) is fine; changing it isn't.
            if setsSomething, w.contains("TRANSACTION_READ_ONLY") || w.contains("TX_READ_ONLY") { return true }
        }
        return false
    }

    // MARK: - Lexer

    /// Split `sql` into statements, each a list of its upper-cased code words.
    /// String literals contribute their contents as one word prefixed with a
    /// quote (so settings named in strings are still seen by
    /// `unlocksReadOnly`, but never count as keywords); quoted identifiers and
    /// comments contribute nothing. MySQL's executable comments (`/*! … */`,
    /// `/*+ … */` hints are plain comments) are code.
    static func split(_ sql: String, dialect: Dialect, backslashEscapes: Bool? = nil) -> [[String]] {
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
                while i < n, s[i] != "\n" { i += 1 }
                continue
            }
            if dialect == .mysql, c == "#" {
                flushWord()
                while i < n, s[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", next == "*" {
                flushWord()
                if dialect == .mysql, i + 2 < n,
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
            if c == "'" || (dialect == .mysql && c == "\"") {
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
                i += 1
                while i < n {
                    let d = s[i]
                    if backslash, d == "\\", i + 1 < n { lit.unicodeScalars.append(s[i + 1]); i += 2; continue }
                    if d == quote {
                        if i + 1 < n, s[i + 1] == quote { lit.unicodeScalars.append(d); i += 2; continue }
                        i += 1; break
                    }
                    lit.unicodeScalars.append(d); i += 1
                }
                cur.append("'" + lit.uppercased())
                continue
            }
            // Quoted identifiers: never keywords.
            if (dialect == .postgres && c == "\"") || (dialect == .mysql && c == "`") {
                flushWord()
                let quote = c
                i += 1
                while i < n {
                    if s[i] == quote {
                        if i + 1 < n, s[i + 1] == quote { i += 2; continue }
                        i += 1; break
                    }
                    i += 1
                }
                cur.append("\"")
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
            guard let firstCode = stmt.firstIndex(where: { !$0.hasPrefix("'") && $0 != "\"" }) else { return [] }
            return Array(stmt[firstCode...])
        }
    }
}
