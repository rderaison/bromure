import Foundation
import CryptoKit
import JavaScriptCore
import SwiftUI
import WebKit

/// Imported documents are local to a single chat. Only the file picker
/// can supply HTML. The transcript and workspace feed have no HTML field.
struct ClaudeDashboardImport: Codable {
    let panel: String
    let html: String?
    static let limit = 4 * 1024 * 1024
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = NSLocalizedString(message, comment: "dashboard import") }
    }

    var mod: AgentMod? {
        guard var result = AgentMod.parse("show_mod", panel), result.id.hasPrefix("import-"),
              result.files.isEmpty, result.media.isEmpty, result.actions?.isEmpty != false else { return nil }
        result.localHTML = html
        return result
    }

    static func read(_ url: URL) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = url.hasDirectoryPath ? url.appendingPathComponent("hooks/register.tsx") : url
        if url.hasDirectoryPath, !file.resolvingSymlinksInPath().path.hasPrefix(url.resolvingSymlinksInPath().path + "/") {
            throw Failure("Choose a mod whose registration file is inside its folder.")
        }
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure("Choose a dashboard file or a Claude mod folder containing hooks/register.tsx.")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let name = file.lastPathComponent == "register.tsx"
            ? file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent + ".tsx" : file.lastPathComponent
        return try convert(handle.read(upToCount: limit + 1) ?? Data(), name: name)
    }

    static func convert(_ data: Data, name: String) throws -> Self {
        let ext = (name as NSString).pathExtension.lowercased()
        let isHTML = ["htm", "html"].contains(ext)
        guard data.count <= (isHTML ? limit : 512 * 1024) else {
            throw Failure("Use a file under 4 MiB for HTML or 512 KiB for other formats.")
        }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Choose a nonempty UTF-8 dashboard file.")
        }
        let id = "import-" + UUID().uuidString.lowercased()
        let panel: String
        if isHTML {
            guard text.range(of: #"<[a-zA-Z!]"#, options: .regularExpression) != nil else {
                throw Failure("This file doesn’t contain an HTML dashboard.")
            }
            let title = String((name as NSString).deletingPathExtension.prefix(96))
            let metadata = ["id": id, "title": title.isEmpty ? "Claude dashboard" : title,
                            "note": NSLocalizedString("Local HTML · External resources and navigation are blocked.", comment: "dashboard import")]
            panel = String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
        } else {
            guard let context = JSContext() else { throw Failure("The dashboard reader is unavailable.") }
            func resource(_ name: String) throws -> String {
                guard let url = acResourceBundle.url(forResource: name, withExtension: "js", subdirectory: "vega")
                else { throw Failure("Missing dashboard reader. Reinstall the app.") }
                return try String(contentsOf: url, encoding: .utf8)
            }
            // Only bundled parser code runs. Source is an argument, never script.
            if !["json", "svg"].contains(ext) {
                context.evaluateScript(try resource("claude-syntax").replacingOccurrences(of: "export const parseTSX", with: "var parseTSX"))
            }
            let script = try resource("claude-import").replacingOccurrences(of: "import {parseTSX} from './claude-syntax.js';", with: "")
                .replacingOccurrences(of: "export function ", with: "function ")
            context.evaluateScript(script)
            guard let parse = context.objectForKeyedSubscript("dashboardJSON"), !parse.isUndefined,
                  let result = parse.call(withArguments: [text, name, id]), context.exception == nil,
                  let json = result.toString() else {
                let said = context.exception?.toString().map { $0.hasPrefix("Error: ") ? String($0.dropFirst(7)) : $0 }
                throw Failure(String((said ?? "Couldn’t read this Claude dashboard.").prefix(320)))
            }
            panel = json
        }
        let record = Self(panel: panel, html: isHTML ? text : nil)
        guard record.mod != nil else {
            throw Failure("The converted panel doesn’t fit Bromure’s widget format. Try a smaller dashboard or export standalone HTML.")
        }
        return record
    }

    static func directory(_ scope: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let key = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent("BromureAC/ImportedMods/" + key, isDirectory: true)
    }

    func save(in scope: String) throws -> AgentMod {
        guard let mod else { throw Failure("Invalid panel.") }
        let dir = try Self.directory(scope)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: dir.appendingPathComponent(mod.id + ".json"), options: .atomic)
        return mod
    }

    static func load(_ scope: String) -> [AgentMod] {
        guard let dir = try? directory(scope), let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else { return [] }
        return files.compactMap { url -> AgentMod? in
            guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(Self.self, from: data),
                  let mod = record.mod, url.lastPathComponent == mod.id + ".json" else { return nil }
            return mod
        }.sorted { $0.title < $1.title }
    }

    static func remove(_ mod: AgentMod, from scope: String) throws {
        guard mod.id.hasPrefix("import-") else { return }
        try FileManager.default.removeItem(at: directory(scope).appendingPathComponent(mod.id + ".json"))
    }
}

#if os(macOS)
private typealias DashboardViewType = NSViewRepresentable
#else
private typealias DashboardViewType = UIViewRepresentable
#endif

/// No app script bridge, cookies, file base URL or external navigation.
struct ImportedHTMLView: DashboardViewType {
    let source: String
    final class Navigation: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }
    func makeCoordinator() -> Navigation { Navigation() }
    private func make(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.loadHTMLString(Self.document(source), baseURL: nil)
        return web
    }
    static func document(_ html: String) -> String {
        """
        <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; form-action 'none'; base-uri 'none'; frame-src 'none'; worker-src 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        """ + html
    }
    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { make(context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    #else
    func makeUIView(context: Context) -> WKWebView { make(context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    #endif
}
