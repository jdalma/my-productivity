// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ControlTower",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TowerCore", targets: ["TowerCore"]),
        .executable(name: "tower-cli", targets: ["tower-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.5"),
    ],
    targets: [
        .target(name: "TowerCore", resources: [.copy("Resources")]),
        .executableTarget(name: "tower-cli", dependencies: ["TowerCore"]),
        .executableTarget(name: "TowerApp", dependencies: ["TowerCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .target(name: "TowerTestSupport", path: "Tests/TowerTestSupport"),
        .testTarget(name: "TowerCoreTests", dependencies: ["TowerCore", "TowerTestSupport"], exclude: ["Fixtures"]),
        .testTarget(name: "TowerAppTests", dependencies: ["TowerApp", "TowerCore", "TowerTestSupport"]),
    ]
)
