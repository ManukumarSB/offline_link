// swift-tools-version: 5.9
// Swift Package Manager manifest, used by Flutter when SwiftPM is enabled.
// CocoaPods users get the same sources through ../offline_link.podspec.

import PackageDescription

let package = Package(
  name: "offline_link",
  platforms: [
    .iOS("13.0")
  ],
  products: [
    .library(name: "offline-link", targets: ["offline_link"])
  ],
  dependencies: [],
  targets: [
    .target(
      name: "offline_link",
      dependencies: [],
      resources: [
        .process("PrivacyInfo.xcprivacy")
      ]
    )
  ]
)
