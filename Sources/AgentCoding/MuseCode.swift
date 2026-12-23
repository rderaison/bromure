import Foundation

/// Muse Code (Meta's `muse` CLI): what Bromure needs to know of it.
///
/// A native binary (Rust, rustls) that trusts the system CA store and
/// `SSL_CERT_FILE`, so the guest's MITM CA covers it like every other agent.
/// It signs in two ways: an API key (`META_API_KEY`, pay as you go) or a
/// Meta account through OAuth's device flow on auth.meta.com (a
/// subscription), kept in ~/.config/muse/auth.json. Either way it calls
/// Meta's model API, OpenAI-compatible, on api.meta.ai with a Bearer token.
enum MuseCode {
    /// The model API's host: where its key or sign-in token is swapped in.
    static let apiHost = "api.meta.ai"
    /// The model API's base (callers add `/v1/...`).
    static let apiBase = "https://\(apiHost)"
    /// Meta's sign-in service (OAuth device flow, token refresh).
    static let authHost = "auth.meta.com"
    /// Where the launcher downloads the `muse` binary (release manifest and
    /// artifacts, sha256-checked).
    static let downloadHost = "lookaside.facebook.com"
    /// The variable `muse` reads its API key from (before any stored key or
    /// sign-in).
    static let apiKeyVariable = "META_API_KEY"
    /// Muse Spark's newest model (what Fusion asks when none is picked).
    /// Muse Code itself runs its own default unless the workspace picks one.
    static let defaultModel = "muse-spark-1.3"
    /// The models offered in the Models settings.
    static let models = ["muse-spark-1.3", "muse-spark-1.2"]
}
