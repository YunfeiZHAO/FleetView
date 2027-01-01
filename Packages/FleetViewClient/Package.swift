// swift-tools-version:5.9
import PackageDescription

// FleetViewClient: the wire format between a FleetView and its clients (`/state`, `/stream`,
// `/term` and the rest) and the connection logic that talks it. The iPhone app (iOS/project.yml)
// depends on this package alone; the Mac app's package (the repo root) depends on it too, so the
// server that encodes a type and the phone that decodes it are compiled from the same source and
// cannot drift. The dependency only ever points this way: nothing here may import the Mac app.
//
// Foundation (and CryptoKit) only — it has to build for iOS.
let package = Package(
    name: "FleetViewClient",
    platforms: [.macOS(.v14), .iOS("18.0")],   // a string: tools 5.9 has no `.v18`
    products: [
        .library(name: "FleetViewClient", targets: ["FleetViewClient"]),
    ],
    targets: [
        .target(
            name: "FleetViewClient",
            path: "Sources/FleetViewClient"
        ),
        // `swift run --package-path Packages/FleetViewClient FleetViewClientTests` — an executable
        // over an XCTest-shaped shim, for the same reason as the root's FleetViewAuditTests.
        .executableTarget(
            name: "FleetViewClientTests",
            dependencies: ["FleetViewClient"],
            path: "Tests/FleetViewClientTests"
        ),
    ]
)
