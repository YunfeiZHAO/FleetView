// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FleetView",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.2.0"),
        // The wire types the server encodes and the iPhone app decodes, in their own package so the
        // iPhone app builds from that package alone and never from this one
        // (Packages/FleetViewClient/Package.swift).
        .package(path: "Packages/FleetViewClient"),
    ],
    targets: [
        // The audit engine is deliberately a separate, UI-free target: Foundation only, no SwiftUI,
        // no AppKit, no AppState. That keeps it unit-testable without launching an app, and enforces
        // the architectural rule that logging never reaches up into the view layer.
        .target(
            name: "FleetViewAudit",
            path: "Sources/FleetViewAudit"
        ),
        // The file window's logic that does not need a window: reading and writing text exactly,
        // the read-only git runner and its parsers, quick-open matching. Foundation only, like the
        // audit engine, so the test executable can exercise it without an app.
        .target(
            name: "FleetViewFiles",
            path: "Sources/FleetViewFiles"
        ),
        // Paired devices and their tokens (`~/.fleetview/devices.json`), and the pairing code on
        // offer. Server side only; Foundation + CryptoKit, so the test executable covers it.
        .target(
            name: "FleetViewAuth",
            dependencies: [.product(name: "FleetViewClient", package: "FleetViewClient")],
            path: "Sources/FleetViewAuth"
        ),
        // The PTY bridge behind `/term` (Sources/FleetViewTerm/TermBridge.swift), in its own
        // target so the test executable can drive it against a SCRATCH tmux socket. macOS-only in
        // practice (PTYs are Darwin), never built for iOS.
        .target(
            name: "FleetViewTerm",
            path: "Sources/FleetViewTerm"
        ),
        .executableTarget(
            name: "FleetView",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                "FleetViewAudit",
                "FleetViewAuth",
                .product(name: "FleetViewClient", package: "FleetViewClient"),
                "FleetViewFiles",
                "FleetViewTerm",
            ],
            path: "Sources/FleetView"
        ),
        // Run with `swift run FleetViewAuditTests`.
        //
        // Not a `.testTarget`: this machine has Command Line Tools but no full Xcode, so SwiftPM
        // can reach neither XCTest nor swift-testing and `swift test` fails outright. The suite is
        // therefore a plain executable with a small XCTest-compatible shim (see TestHarness.swift),
        // which keeps the tests runnable here and one edit away from real XCTest later.
        .executableTarget(
            name: "FleetViewAuditTests",
            dependencies: ["FleetViewAudit", "FleetViewAuth", "FleetViewFiles", "FleetViewTerm",
                           .product(name: "FleetViewClient", package: "FleetViewClient")],
            path: "Tests/FleetViewAuditTests"
        ),
    ]
)
