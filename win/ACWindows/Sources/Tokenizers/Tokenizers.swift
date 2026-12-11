import Foundation

// The part of swift-transformers' Tokenizers the prompt-injection
// classifier uses (Sources/AgentCoding/Mitm/PromptInjectionClassifier.swift),
// for Windows, where swift-transformers doesn't build: its Hub depends on
// swift-huggingface, whose file lock and glob matching are POSIX-only and
// whose dependency graph (async-http-client, swift-configuration, its own
// swift-nio-ssl) doesn't resolve beside this package's patched NIOSSL.
//
// Loading a tokenizer throws `unavailable`: the classifier then reports its
// model as not loaded and the policy takes its "model unavailable" path, as
// on a host without the model (or, on Linux, without onnxruntime). A
// tokenizer.json implementation (the model's DeBERTa-v3 Unigram) can take
// its place here without touching the shared classifier.

public protocol Tokenizer: Sendable {
    func encode(text: String) -> [Int]
}

public enum TokenizerError: Error, CustomStringConvertible {
    case unavailable
    public var description: String {
        "tokenizers are not available in the Windows build (swift-transformers doesn't build on Windows)"
    }
}

public enum AutoTokenizer {
    public static func from(modelFolder: URL) async throws -> any Tokenizer {
        throw TokenizerError.unavailable
    }
}
