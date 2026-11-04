// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FlagFix",
    platforms: [
        .iOS(.v13),
        .macOS(.v10_15),
        .tvOS(.v13),
        .watchOS(.v6),
    ],
    products: [
        .library(name: "FlagFix", targets: ["FlagFix"]),
    ],
    targets: [
        .target(name: "FlagFix"),
        .testTarget(name: "FlagFixTests", dependencies: ["FlagFix"]),
    ]
)
