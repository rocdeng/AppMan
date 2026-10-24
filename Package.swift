// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "AppMan",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "AppManCore", targets: ["AppManCore"]),
        .executable(name: "AppMan", targets: ["AppManApp"]),
        .executable(name: "AppManRecipeProbe", targets: ["AppManRecipeProbe"])
    ],
    targets: [
        .target(name: "AppManCore"),
        .executableTarget(
            name: "AppManApp",
            dependencies: ["AppManCore"]
        ),
        .executableTarget(
            name: "AppManRecipeProbe",
            dependencies: ["AppManCore"]
        ),
        .testTarget(
            name: "AppManCoreTests",
            dependencies: ["AppManCore"],
            resources: [
                .copy("Fixtures")
            ]
        ),
        .testTarget(
            name: "AppManAppTests",
            dependencies: ["AppManApp", "AppManCore"],
            resources: [
                .copy("Fixtures")
            ]
        )
    ]
)
