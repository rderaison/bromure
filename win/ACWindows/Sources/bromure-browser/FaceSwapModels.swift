import ACWindows
import CWinPlatform
import Foundation
import SandboxEngine
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The face swap's models (macOS's FaceSwapEngine downloads the same two
/// from the same places; the detector is InsightFace's, from the ArcFace
/// model's set, where macOS uses Apple's Vision), checked against the
/// SHA-256 of the files they were tested with, in %LOCALAPPDATA%\bromure\models.
enum FaceSwapModels {
    static let models: [(name: String, url: String, sha256: String)] = [
        ("det_10g.onnx", "https://huggingface.co/public-data/insightface/resolve/main/models/buffalo_l/det_10g.onnx",
         "5838f7fe053675b1c7a08b633df49e7af5495cee0493c7dcf6697200b85b5b91"),
        ("w600k_r50.onnx", "https://huggingface.co/public-data/insightface/resolve/main/models/buffalo_l/w600k_r50.onnx",
         "4c06341c33c2ca1f86781dab0e829f88ad5b64be9fba56e56bc9ebdefc619e43"),
        ("inswapper_128.onnx", "https://huggingface.co/hacksider/deep-live-cam/resolve/main/inswapper_128.onnx",
         "e4a3f08c753cb72d04e10aa0f7dbe3deebbf39567d4ead6dce08e98aa49e16af"),
    ]

    static var directory: String { BrowserPaths.localAppData + "/bromure/models" }

    static var ready: Bool {
        models.allSatisfy { FileManager.default.fileExists(atPath: directory + "/" + $0.name) }
    }

    /// The models downloaded and checked (about 745 MB); progress as lines.
    static func download(progress: @escaping (String) -> Void) async throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for m in models where !FileManager.default.fileExists(atPath: directory + "/" + m.name) {
            let part = URL(fileURLWithPath: directory + "/" + m.name + ".part")
            try? FileManager.default.removeItem(at: part)
            progress("Downloading \(m.name)...")
            try await ImageFetch.download(from: URL(string: m.url)!, to: part) { done, total in
                if total > 0 { progress("Downloading \(m.name)... \(done * 100 / total)%") }
            }
            let got = try ImageFetch.sha256Streaming(of: part)
            guard got == m.sha256 else {
                try? FileManager.default.removeItem(at: part)
                throw ValidationErrorText("\(m.name): SHA-256 mismatch (\(got))")
            }
            try FileManager.default.moveItem(atPath: part.path, toPath: directory + "/" + m.name)
        }
    }
}
