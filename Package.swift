// swift-tools-version: 6.0
// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "dory2-metal",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DoryKit", targets: ["DoryKit"]),                  // the model, for an app
        .library(name: "DoryServer", targets: ["DoryServer"]),            // the HTTP server
        .executable(name: "dory", targets: ["dory"]),                     // the command-line program
    ],
    targets: [
        .target(name: "DoryKit"),
        .target(name: "DoryServer", dependencies: ["DoryKit"]),
        .target(name: "DoryTerminal", dependencies: ["DoryKit"]),         // the chat, and answers with bold text, lists and tables
        .target(name: "DoryAgents", dependencies: ["DoryKit"]),           // starts coding agents that use the model
        .executableTarget(name: "dory", dependencies: ["DoryKit", "DoryServer", "DoryTerminal", "DoryAgents"]),
        .executableTarget(name: "dory-check", dependencies: ["DoryKit"]), // measures speed and accuracy of the engine
        .testTarget(name: "DoryKitTests", dependencies: ["DoryKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "DoryServerTests", dependencies: ["DoryServer"]),
        .testTarget(name: "DoryTerminalTests", dependencies: ["DoryTerminal"]),
        .testTarget(name: "DoryAgentsTests", dependencies: ["DoryAgents", "DoryServer"]),
    ],
    swiftLanguageModes: [.v5]
)
