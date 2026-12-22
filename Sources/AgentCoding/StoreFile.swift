import Foundation

/// How the app's JSON stores read their file. One entry this build can't
/// read (written by a newer one, or damaged) used to empty the whole store,
/// and the next save wrote that emptiness over the good file.
enum StoreFile {
    /// A list read entry by entry: what can't be read is counted, not fatal.
    struct Each<T: Decodable>: Decodable {
        var items: [T] = []
        var lost = 0

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            while !c.isAtEnd {
                if let item = try? c.decode(T.self) {
                    items.append(item)
                } else {
                    _ = try c.decode(Anything.self)   // step over it
                    lost += 1
                }
            }
        }
    }

    private struct Anything: Decodable { init(from decoder: Decoder) {} }

    /// Read `P` from `url`. When nothing, or not everything (`lost`), could
    /// be read, the file is kept beside itself first (`setAside`).
    static func read<P: Decodable>(_ type: P.Type, from url: URL, decoder: JSONDecoder,
                                   lost: (P) -> Int) -> P? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        do {
            let p = try decoder.decode(P.self, from: data)
            let n = lost(p)
            if n > 0 { setAside(url, "\(n) of its entries can't be read") }
            return p
        } catch {
            setAside(url, "it can't be read: \(error)")
            return nil
        }
    }

    /// Copy `url` to "<name>.unreadable-<its date>", once per version of it.
    @discardableResult
    static func setAside(_ url: URL, _ why: String) -> URL? {
        let at = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? Date()
        let fm = FileManager.default
        var ms = Int(at.timeIntervalSince1970 * 1000)
        var copy: URL { url.appendingPathExtension("unreadable-\(ms)") }
        // Another version damaged in the same millisecond: the next one's name.
        while fm.fileExists(atPath: copy.path), !fm.contentsEqual(atPath: url.path, andPath: copy.path) { ms += 1 }
        BACDebug.log("store", "\(url.lastPathComponent): \(why) — kept as \(copy.lastPathComponent)")
        if !fm.fileExists(atPath: copy.path) {
            do { try fm.copyItem(at: url, to: copy) } catch { return nil }
        }
        return copy
    }
}
