// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AOXPlayer",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "AOXPlayer", targets: ["AOXPlayer"]),
    ],
    dependencies: [
        .package(path: "../AOXFoundationKit"),
        .package(url: "https://github.com/SnapKit/SnapKit.git", from: "5.7.0"),
        .package(url: "https://github.com/ReactiveX/RxSwift.git", from: "6.7.0"),
    ],
    targets: [
        .target(
            name: "AOXPlayer",
            dependencies: [
                "AOXFoundationKit",
                "SnapKit",
                .product(name: "RxSwift", package: "RxSwift"),
                .product(name: "RxCocoa", package: "RxSwift"),
            ],
            path: "Sources/AOXPlayer"
        ),
        .testTarget(
            name: "AOXPlayerTests",
            dependencies: ["AOXPlayer"],
            path: "Tests/AOXPlayerTests"
        ),
    ]
)
