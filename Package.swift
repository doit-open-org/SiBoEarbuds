// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "SiBoEarbuds",
  platforms: [.iOS(.v16), .macOS(.v12)],
  products: [.library(name: "SiBoProtocol", targets: ["SiBoProtocol"])],
  targets: [
    .target(name: "SiBoProtocol", path: "Core",
      exclude: ["DevicePanel.swift", "EarbudFeatures.swift", "IntercomCall.swift", "IntercomProtocol.swift", "UserFacingError.swift"]),
    .testTarget(name: "SiBoProtocolTests", dependencies: ["SiBoProtocol"], path: "Tests",
      exclude: ["FeatureTests.swift", "DeviceStatusTests.swift", "FirmwareTests.swift", "NavigationTests.swift",
        "VoiceAndTransferTests.swift", "relay-vectors.json"],
      sources: ["ProtocolTests.swift"], resources: [.copy("vectors.json")])
  ]
)
