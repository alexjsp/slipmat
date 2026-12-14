// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "SlipmatKit",
  platforms: [.iOS(.v26), .macOS(.v26), .tvOS(.v26)],
  products: [
    .library(name: "SonosKit", targets: ["SonosKit"]),
    .library(name: "SlipmatCore", targets: ["SlipmatCore"]),
  ],
  targets: [
    .target(name: "SonosKit"),
    .target(name: "SlipmatCore", dependencies: ["SonosKit"]),
    .testTarget(name: "SonosKitTests", dependencies: ["SonosKit"], resources: [.copy("Fixtures")]),
    .testTarget(name: "SlipmatCoreTests", dependencies: ["SlipmatCore"]),
  ]
)
