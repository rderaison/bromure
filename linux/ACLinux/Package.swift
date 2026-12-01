// swift-tools-version: 6.0
import PackageDescription

// ACLinux: the Linux implementations behind Bromure AC's platform protocols
// (Firecracker/KVM VMs, hybrid vsock, guest CIDs). A package of its own until the
// ACCore carve-out lands, so the root package stays untouched. Linux-only.
let package = Package(
    name: "ACLinux",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ACLinux", targets: ["ACLinux"]),
        .executable(name: "bromure-ac", targets: ["bromure-ac"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // The shared SSH server (Sources/AgentCoding/RemoteAccessServer.swift), as the app builds it.
        .package(url: "https://github.com/apple/swift-nio-ssh.git", from: "0.9.0"),
        // Enrollment's X.509 handling, as the app builds it.
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
        // The workspaces' intercepting proxy (TLS termination for the stand-in swaps).
        // 2.37.6: an IP-literal upstream's certificate bound to the connected
        // address under .fullVerification (MitmProxy, KubeUpstreamTrust rely on it).
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.6"),
        // SandboxEngine's policy parser, as the app builds it.
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
        // The prompt-injection detectors' tokenizers, as the app builds them
        // (the same 1.2.x range as the root Package.swift).
        .package(url: "https://github.com/huggingface/swift-transformers", "1.2.0" ..< "1.3.0"),
    ],
    targets: [
        // The content-coding decoders link the system's zlib and libbrotlidec
        // (macOS: Compression.framework).
        .target(name: "CACLinuxShims", linkerSettings: [.linkedLibrary("z"), .linkedLibrary("brotlidec")]),
        // onnxruntime's C API, loaded at run time (dlopen), over its vendored
        // headers (Sources/COrtShim/ort/README.md): nothing links against it.
        .target(name: "COrtShim", exclude: ["ort/LICENSE", "ort/README.md"], linkerSettings: [.linkedLibrary("dl")]),
        // macOS's SandboxEngine module: its portable files (symlinks into
        // Sources/SandboxEngine) and the Linux stand-ins under Linux/.
        .target(
            name: "SandboxEngine",
            dependencies: [
                // zlib, for OpenShellWebSocket's permessage-deflate (Linux/).
                "CACLinuxShims",
                .product(name: "Yams", package: "Yams"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            // Swift 5 mode, as the app builds it.
            swiftSettings: [.define("BROMURE_LINUX"), .swiftLanguageMode(.v5)]),
        .target(
            name: "ACLinux",
            dependencies: [
                "CACLinuxShims",
                "COrtShim",
                "SandboxEngine",
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOTLS", package: "swift-nio"),
                // The ws-relay listener's WebSocket to bromure.io (WSRelayLinkNIO.swift).
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                // The remote menu (`__remote-menu`) is a shared ParsableCommand.
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            // Shared macOS sources (Sources/ACLinux/_shared) build with their
            // Linux stand-ins under this flag, in Swift 5 mode as the app
            // builds them (they share one module with the daemon's code).
            swiftSettings: [.define("BROMURE_LINUX"), .swiftLanguageMode(.v5)]),
        // The headless Linux daemon and its CLI.
        .executableTarget(
            name: "bromure-ac",
            dependencies: [
                "ACLinux",
                "CACLinuxShims",
                "SandboxEngine",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]),
        .testTarget(
            name: "ACLinuxTests",
            dependencies: [
                "ACLinux",
                "CACLinuxShims",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]),
        // Boots the baked amd64 image under KVM; skips itself without
        // /dev/kvm, /dev/vhost-vsock access, or the image.
        .testTarget(
            name: "ACLinuxIntegrationTests",
            dependencies: [
                "ACLinux",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]),
    ]
)
