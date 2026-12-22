import Foundation

/// A JSON array of records, read at start and rewritten whole. What is on
/// disk is always whole: one record that can't be read doesn't take the
/// others with it, a failed write leaves the previous file, and a file that
/// couldn't be read in full is kept aside before another takes its place.
struct RecordFile {
    let url: URL
    private var damaged = false

    init(_ url: URL) { self.url = url }

    /// The records that can be read; `problem` when that isn't all of them.
    mutating func load<T: Decodable>(_ type: T.Type, decoder: JSONDecoder) -> (records: [T], problem: String?) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile {
            return ([], nil)
        } catch {
            damaged = true
            return ([], error.localizedDescription)
        }
        guard !data.isEmpty else { return ([], nil) }
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            damaged = true
            return ([], "it isn't a list of records")
        }
        let records = list.compactMap { item -> T? in
            guard JSONSerialization.isValidJSONObject(item),
                  let d = try? JSONSerialization.data(withJSONObject: item) else { return nil }
            return try? decoder.decode(T.self, from: d)
        }
        let bad = list.count - records.count
        guard bad > 0 else { return (records, nil) }
        damaged = true
        return (records, "\(bad) of \(list.count) records couldn't be read")
    }

    /// Replaces the file, keeping a damaged one as `<name>.unreadable-<time>`.
    mutating func save(_ data: Data) throws {
        if damaged {
            let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            do { try FileManager.default.moveItem(at: url, to: aside) } catch CocoaError.fileNoSuchFile {}
            damaged = false
        }
        try data.write(to: url, options: .atomic)
    }
}
