// swift-tools-version: 6.0
import PackageDescription

// ACWindows: the Windows implementations behind Bromure AC's platform
// protocols (HCS VMs, HvSocket, DPAPI secrets) and the same headless
// `bromure-ac` daemon and CLI as linux/ACLinux. The sources are ACLinux's
// (and, through it, macOS's), hardlinked into each target's _linked/ by
// scripts/link-sources.py, plus the Windows files beside them. Build with
// scripts/build.sh, which sets up the toolchain and links the sources.
//
// Module names follow ACLinux so shared files compile unchanged:
// - SandboxEngine, as on macOS and Linux;
// - CACLinuxShims: the C shims, implemented for Windows;
// - ACWindows, imported as `ACLinux` by the shared daemon and tests
//   (`-module-alias ACLinux=ACWindows`).
// BROMURE_LINUX means "the headless server build" in shared code;
// BROMURE_WINDOWS narrows it to Windows.
// The CRT's POSIX names (close, read, write, open, ...) are hidden so the
// POSIX layer's (the WinPOSIX target, seen as Glibc: sockets as descriptors, Linux semantics)
// are the only ones in scope; off_t, which the same switch hides, is the
// CRT's _off_t (dispatch's headers need it).
let posixLayer: [SwiftSetting] = [
    .unsafeFlags(["-Xcc", "-D_CRT_DECLARE_NONSTDC_NAMES=0", "-Xcc", "-Doff_t=_off_t"]),
]
// The POSIX layer is the module WinPOSIX, which the server's targets see
// as `Glibc` (`-module-alias`): the shared sources' `import Glibc` and
// `Glibc.close(fd)` resolve to it, while the dependencies, which don't
// have the alias, keep their own Windows code (a module really named
// Glibc would make their `canImport(Glibc)` true). On Linux Foundation
// re-exports Glibc, so files that import only Foundation still see
// in_addr, getaddrinfo, ...; here every file imports the layer implicitly
// to the same effect.
let serverDefines: [SwiftSetting] = [
    .define("BROMURE_LINUX"), .define("BROMURE_WINDOWS"), .swiftLanguageMode(.v5),
    .unsafeFlags(["-module-alias", "Glibc=WinPOSIX", "-Xfrontend", "-import-module", "-Xfrontend", "WinPOSIX"]),
] + posixLayer
let aliasACLinux: [SwiftSetting] = [.unsafeFlags(["-module-alias", "ACLinux=ACWindows"])]

let package = Package(
    name: "ACWindows",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ACWindows", targets: ["ACWindows"]),
        .executable(name: "bromure-ac", targets: ["bromure-ac"]),
    ],
    dependencies: [
        // Vendored (scripts/vendor-deps.py, patches/swift-nio.patch): a local
        // package overrides the transitive URL one, so NIOSSL and NIOSSH use it too.
        .package(path: "Vendor/swift-nio"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // NIOSSH's CSPRNG wrapper traps on Windows: patched (scripts/vendor-deps.py).
        .package(path: "Vendor/swift-nio-ssh"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
        // NIOSSL has no Windows branch upstream: scripts/vendor-deps.py
        // checks out the pinned tag into Vendor/ and applies patches/.
        .package(path: "Vendor/swift-nio-ssl"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
    ],
    targets: [
        // Windows implementations of ACLinux's C shims (same module name).
        // zlib and brotli's decoder, from source (scripts/vendor-deps.py): the
        // system libraries Linux links don't exist on Windows.
        .target(name: "CZlib", path: "Vendor/zlib",
                sources: ["adler32.c", "compress.c", "crc32.c", "deflate.c", "infback.c", "inffast.c",
                          "inflate.c", "inftrees.c", "trees.c", "uncompr.c", "zutil.c"],
                publicHeadersPath: "include",
                cSettings: [.define("_CRT_SECURE_NO_WARNINGS")]),
        .target(name: "CBrotliDec", path: "Vendor/brotli/c",
                sources: ["common/constants.c", "common/context.c", "common/dictionary.c", "common/platform.c",
                          "common/shared_dictionary.c", "common/transform.c",
                          "dec/bit_reader.c", "dec/decode.c", "dec/huffman.c", "dec/state.c"],
                publicHeadersPath: "include"),
        // Windows implementations of ACLinux's C shims (same module name and
        // header); decode.c is Linux's.
        .target(name: "CACLinuxShims", dependencies: ["CZlib", "CBrotliDec"],
                cSettings: [.headerSearchPath("_linked/include"), .define("_CRT_SECURE_NO_WARNINGS")],
                linkerSettings: [.linkedLibrary("ws2_32"), .linkedLibrary("advapi32"), .linkedLibrary("crypt32")]),
        // swift-transformers' Tokenizers API, as far as the prompt-injection
        // classifier uses it; loads throw (see the file).
        .target(name: "Tokenizers", swiftSettings: [.swiftLanguageMode(.v5)]),
        // onnxruntime's C API, loaded at run time (onnxruntime.dll): Linux's
        // acl_ort.c over dlopen/pthread compatibility headers (compat/).
        .target(name: "COrtShim",
                cSettings: [.headerSearchPath("compat"), .headerSearchPath("_linked/include"),
                            .define("_CRT_SECURE_NO_WARNINGS")]),
        // HCS, HvSocket, virtdisk: the Windows platform's C surface.
        .target(name: "CWinPlatform",
                linkerSettings: [.linkedLibrary("computecore"), .linkedLibrary("computestorage"),
                                 .linkedLibrary("windowscodecs"), .linkedLibrary("gdiplus"), .linkedLibrary("virtdisk"), .linkedLibrary("ws2_32"), .linkedLibrary("ole32"),
                                 .linkedLibrary("advapi32"), .linkedLibrary("crypt32")]),
        // The POSIX layer for Windows, seen as Glibc by the server's targets
        // (serverDefines): Linux's names and semantics over Winsock and the
        // CRT (sockets as descriptors, poll, fcntl, getifaddrs, pread, ...).
        .target(name: "CGlibcTypes"),
        .target(name: "WinPOSIX", dependencies: ["CWinPlatform", "CGlibcTypes"],
                swiftSettings: [.swiftLanguageMode(.v5)] + posixLayer,
                linkerSettings: [.linkedLibrary("ws2_32"), .linkedLibrary("iphlpapi"), .linkedLibrary("bcrypt"),
                                 .linkedLibrary("advapi32")]),
        .target(
            name: "SandboxEngine",
            dependencies: [
                "WinPOSIX",
                "CACLinuxShims",
                // GzipStream (ImageFetch's gunzip on Windows).
                "CZlib",
                .product(name: "Yams", package: "Yams"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            swiftSettings: serverDefines),
        .target(
            name: "ACWindows",
            dependencies: [
                "WinPOSIX",
                "CACLinuxShims",
                "COrtShim",
                "CWinPlatform",
                "Tokenizers",
                "SandboxEngine",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOTLS", package: "swift-nio"),
                // The ws-relay link (WSRelayLinkNIO.swift, shared with Linux).
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: serverDefines),
        // The control socket on a loopback TCP port, for an SSH tunnel where
        // the SSH server can't forward a Unix socket (Win32-OpenSSH); see the file.
        .executableTarget(name: "control-relay", dependencies: ["WinPOSIX", "CWinPlatform"],
                          swiftSettings: serverDefines),
        // The MITM's upstream dial shape, alone (TCP_NODELAY, NIOSSL).
        .executableTarget(name: "tls-probe", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"), .product(name: "NIOTLS", package: "swift-nio")]),
        // A quick check of the POSIX layer on its own.
        .executableTarget(name: "winposix-selftest", dependencies: ["WinPOSIX", "CWinPlatform"],
                          swiftSettings: serverDefines),
        // The browser's virtio devices (GPU, sound), emulated in-process over HDV.
        .target(name: "CVirtioGPUWire"),
        .target(name: "CVirtioGPU", dependencies: ["CVirtioGPUWire"],
                cSettings: [.define("_CRT_SECURE_NO_WARNINGS")],
                linkerSettings: [.linkedLibrary("vmdevicehost"), .linkedLibrary("computecore"), .linkedLibrary("d3d11"),
                                 .linkedLibrary("dxgi"), .linkedLibrary("dxguid"), .linkedLibrary("advapi32"),
                                 .linkedLibrary("gdi32"), .linkedLibrary("user32"), .linkedLibrary("ole32"),
                                 .linkedLibrary("userenv"), .linkedLibrary("mfplat"), .linkedLibrary("mf"),
                                 .linkedLibrary("mfreadwrite"), .linkedLibrary("mfuuid"), .linkedLibrary("crypt32"),
                                 .linkedLibrary("cryptui"), .linkedLibrary("wintrust"), .linkedLibrary("bcrypt")]),
        // The camera's face swap over ONNX Runtime's C API (its headers from
        // scripts/fetch-onnxruntime.py; without them, a stub that says so).
        .target(name: "CFaceSwap",
                cSettings: [.define("_CRT_SECURE_NO_WARNINGS"),
                            .unsafeFlags(["-I", Context.packageDirectory + "/.build/onnxruntime/include"])],
                linkerSettings: [.linkedLibrary("windowscodecs"), .linkedLibrary("ole32")]),
        // The app's own windows' content (profile settings, launch picker):
        // WebView2 (its SDK's header from scripts/fetch-webview2.py; its
        // loader DLL beside the program, the runtime Windows 11's).
        .target(name: "CWebView",
                cSettings: [.unsafeFlags(["-I", Context.packageDirectory + "/.build/webview2/include"])],
                linkerSettings: [.linkedLibrary("dwmapi"), .linkedLibrary("advapi32"), .linkedLibrary("ole32"),
                                 .linkedLibrary("windowscodecs"), .linkedLibrary("crypt32"), .linkedLibrary("webauthn")]),
        // (The VirGL renderer worker, bromure-gpu.exe, is plain C built by
        // scripts/build-gpu-worker.sh: SwiftPM links its executables with
        // the Swift runtime.)
        // The Bromure (web) browser on Windows: its image bake and sessions.
        .executableTarget(
            name: "bromure-browser",
            dependencies: [
                "ACWindows",
                "CVirtioGPU",
                "CFaceSwap",
                "CWebView",
                "CWinPlatform",
                "WinPOSIX",
                "CACLinuxShims",
                "SandboxEngine",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: serverDefines,
            linkerSettings: [.linkedLibrary("shell32"), .linkedLibrary("msimg32"), .linkedLibrary("comdlg32"), .linkedLibrary("crypt32"), .linkedLibrary("bcrypt"),
                             // A GUI program: no console window from the Start menu
                             // (console.c attaches the terminal's for the CLI).
                             // Common Controls 6: today's look for dialogs' and the Open
                             // dialog's controls (an embedded manifest). Its icon
                             // (assets/bromure-browser.res, from assets/bromure.rc).
                             .unsafeFlags(["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup",
                                           "-Xlinker", "/MANIFEST:EMBED", "-Xlinker",
                                           "/MANIFESTDEPENDENCY:type='win32' name='Microsoft.Windows.Common-Controls' version='6.0.0.0' processorArchitecture='*' publicKeyToken='6595b64144ccf1df' language='*'",
                                           "-Xlinker", Context.packageDirectory + "/assets/bromure-browser.res"])]),
        .executableTarget(
            name: "bromure-ac",
            dependencies: [
                "ACWindows",
                "WinPOSIX",
                "CACLinuxShims",
                "SandboxEngine",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: serverDefines + aliasACLinux),
    ]
)
