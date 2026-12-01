// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "hcsspike", targets: [
  .target(name: "CHcs", linkerSettings: [.linkedLibrary("computecore"), .linkedLibrary("ws2_32"), .linkedLibrary("ole32")]),
  .executableTarget(name: "hcsspike", dependencies: ["CHcs"], swiftSettings: [.swiftLanguageMode(.v5)]),
])
