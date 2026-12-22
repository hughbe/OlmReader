// swift-tools-version:5.9
// Swift 5.9 and 5.10 build with this manifest. Swift 6 and later use Package@swift-6.0.swift, which is the same but
// builds in the Swift 6 language mode: keep the two in step.

import PackageDescription

let package = Package(
    name: "OlmReader",
    products: [
        .library(name: "OlmReader", targets: ["OlmReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/Inflate", from: "1.0.0"),
    ],
    targets: [
        .target(name: "OlmReader", dependencies: ["Inflate"]),
        .testTarget(name: "OlmReaderTests", dependencies: ["OlmReader"], resources: [.copy("Resources")]),
    ]
)
