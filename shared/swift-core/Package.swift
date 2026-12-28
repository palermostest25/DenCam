// swift-tools-version: 6.0
import PackageDescription

let crypto: Target.Dependency = .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))

let package = Package(
    name: "swift-core",
    platforms: [.macOS(.v15), .iOS(.v17)],
    products: [
        .library(name: "DenCamCore", targets: ["DenCamCore"]),
        .library(name: "DenCamStudioKit", targets: ["DenCamStudioKit"]),
        .library(name: "DenCamCameraKit", targets: ["DenCamCameraKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.4.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.23.1"),
    ],
    targets: [
        .target(name: "DenCamCore", dependencies: [crypto]),
        .target(name: "DenCamStudioKit", dependencies: ["DenCamCore", .product(name: "X509", package: "swift-certificates", condition: .when(platforms: [.macOS]))]),
        .target(name: "DenCamCameraKit", dependencies: ["DenCamCore"]),
        .testTarget(name: "DenCamCameraKitTests", dependencies: ["DenCamCameraKit", "DenCamStudioKit", "DenCamCore"]),
        .testTarget(name: "DenCamCoreTests", dependencies: ["DenCamCore", crypto]),
        .testTarget(name: "DenCamStudioKitTests", dependencies: ["DenCamStudioKit", "DenCamCore"]),
    ],
    swiftLanguageModes: [.v5]
)
