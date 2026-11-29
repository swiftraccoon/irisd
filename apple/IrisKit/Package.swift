// swift-tools-version: 6.2
// The Swift side of the Apple viewer. `just apple-ffi` writes the XCFramework of the binding
// and the Swift that UniFFI generates for it under Generated/. IrisKit is the hand-written
// Swift over them.
import PackageDescription

let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "IrisKit",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "IrisFFI", targets: ["IrisFFI"]),
        .library(name: "IrisKit", targets: ["IrisKit"]),
    ],
    targets: [
        .binaryTarget(name: "iris_ffiFFI", path: "Generated/iris_ffiFFI.xcframework"),
        .target(name: "IrisFFI", dependencies: ["iris_ffiFFI"], path: "Generated/IrisFFI"),
        .target(name: "IrisKit", dependencies: ["IrisFFI"], swiftSettings: strict),
        .target(name: "LiveBytes", path: "Tests/LiveBytes", swiftSettings: strict),
        .testTarget(
            name: "IrisFFITests", dependencies: ["IrisFFI", "LiveBytes"], swiftSettings: strict),
        .testTarget(
            name: "IrisKitTests", dependencies: ["IrisKit", "IrisFFI", "LiveBytes"],
            swiftSettings: strict),
    ],
    swiftLanguageModes: [.v6]
)
