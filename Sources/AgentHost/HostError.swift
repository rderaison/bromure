import Foundation

/// A refused or failed request: the HTTP status and what the user reads.
enum HostError: Error {
    case bad(String), notFound(String), busy(String), failed(String), notSupported(String)
    var status: Int {
        switch self {
        case .bad: return 400
        case .notFound: return 404
        case .busy: return 409
        case .failed: return 500
        case .notSupported: return 501
        }
    }
    var message: String {
        switch self {
        case .bad(let m), .notFound(let m), .busy(let m), .failed(let m), .notSupported(let m): return m
        }
    }
}
