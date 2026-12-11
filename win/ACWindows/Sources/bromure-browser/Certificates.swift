import Foundation
import SandboxEngine

/// Certificates the profile settings import (macOS: ProfileSettingsView's
/// loadCertificateAsPEM): PEM files (one or more blocks) and DER files.
enum Certificates {
    /// PEM blocks, each named by the "# name" line before it.
    static func parsePEMs(_ text: String) -> [CustomRootCA] {
        var out: [CustomRootCA] = []
        var name: String?
        var block: [String]?
        for raw in text.split(whereSeparator: \.isNewline).map(String.init) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if block == nil, line.hasPrefix("#") { name = line.dropFirst().trimmingCharacters(in: .whitespaces) }
            if line == "-----BEGIN CERTIFICATE-----" { block = [line]; continue }
            if var b = block {
                b.append(line)
                if line == "-----END CERTIFICATE-----" {
                    out.append(CustomRootCA(name: name ?? "Certificate \(out.count + 1)", pem: b.joined(separator: "\n") + "\n"))
                    block = nil
                    name = nil
                } else {
                    block = b
                }
            }
        }
        return out
    }

    /// A certificate file, PEM or DER, as PEM.
    static func certificate(_ data: Data, name: String) -> CustomRootCA? {
        if let s = String(data: data, encoding: .utf8), s.contains("-----BEGIN CERTIFICATE-----") {
            return parsePEMs("# " + name + "\n" + s).first
        }
        guard data.first == 0x30 else { return nil }  // DER: an ASN.1 SEQUENCE
        let b64 = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return CustomRootCA(name: name, pem: "-----BEGIN CERTIFICATE-----\n" + b64 + "\n-----END CERTIFICATE-----\n")
    }
}
