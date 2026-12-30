// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Eloko",
    platforms: [
        .iOS(.v13),
        .macOS(.v10_15),
        .tvOS(.v13),
        .watchOS(.v6),
    ],
    products: [
        .library(name: "Eloko", targets: ["Eloko"]),
    ],
    targets: [
        .target(name: "Eloko"),
        .testTarget(name: "ElokoTests", dependencies: ["Eloko"]),
    ]
)
