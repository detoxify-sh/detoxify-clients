// swift-tools-version: 6.0
// The Swift client lives in swift/, but SwiftPM resolves a package only from the root of a
// repository, and this folder is the root of the public clients repository. So the manifest
// is here and its targets point into swift/ (as composer.json does for php/).
import PackageDescription

let package = Package(
    name: "DetoxifySh",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9)],
    products: [
        // The example is left out of the products, so depending on this package brings only
        // the library; `swift run DetoxifyAnalyzeExample` still finds it here.
        .library(name: "DetoxifySh", targets: ["DetoxifySh"])
    ],
    targets: [
        .target(name: "DetoxifySh", path: "swift/Sources/DetoxifySh"),
        .executableTarget(
            name: "DetoxifyAnalyzeExample",
            dependencies: ["DetoxifySh"],
            path: "swift/Examples/Analyze"
        ),
        .testTarget(
            name: "DetoxifyShTests",
            dependencies: ["DetoxifySh"],
            path: "swift/Tests/DetoxifyShTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
