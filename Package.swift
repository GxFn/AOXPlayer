// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AOXPlayer",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "AOXPlayer", targets: ["AOXPlayer"]),
    ],
    dependencies: [
        .package(url: "https://github.com/GxFn/AOXFoundationKit.git", from: "0.1.0"),
        .package(url: "https://github.com/GxFn/AOXNetworkKit.git", from: "0.1.0"),
        .package(url: "https://github.com/SnapKit/SnapKit.git", from: "5.7.0"),
        .package(url: "https://github.com/ReactiveX/RxSwift.git", from: "6.7.0"),
    ],
    targets: [
        .target(
            name: "AOXPlayer",
            dependencies: [
                "AOXFoundationKit",
                "AOXNetworkKit",
                "SnapKit",
                .product(name: "RxSwift", package: "RxSwift"),
                .product(name: "RxCocoa", package: "RxSwift"),
            ],
            path: "Sources/AOXPlayer"
        ),
    ]
)
