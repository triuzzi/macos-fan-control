// swift-tools-version: 5.9

import PackageDescription

let package = Package(
  name: "macos-fan-control",
  platforms: [.macOS(.v13)],
  products: [
    .library(name: "FanControlCore", targets: ["FanControlCore"]),
    .executable(name: "fan_control", targets: ["fan_control"]),
  ],
  targets: [
    .target(name: "FanControlCore"),
    .executableTarget(name: "fan_control", dependencies: ["FanControlCore"]),
  ]
)
