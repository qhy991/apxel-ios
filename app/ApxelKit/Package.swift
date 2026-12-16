// swift-tools-version: 6.0
import PackageDescription

// ApxelKit is the logic behind the three screens, with no engine and no UI: the
// model manifest and its digest check, the placement ledger, the capability
// statistics, the engine protocol, and the view models. It builds and tests on
// macOS, which is where the logic is exercised before it reaches a phone.
let package = Package(
    name: "ApxelKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "ApxelKit", targets: ["ApxelKit"]),
    ],
    targets: [
        // One kernel call the Swift side cannot declare on iOS; see apxel_shm.h.
        .target(name: "ApxelShim"),
        .target(name: "ApxelKit", dependencies: ["ApxelShim"]),
        .testTarget(name: "ApxelKitTests", dependencies: ["ApxelKit"]),
    ]
)
