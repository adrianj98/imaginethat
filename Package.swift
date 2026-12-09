// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ImageThat",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .systemLibrary(
            name: "CLibGocryptfs",
            path: "CLibGocryptfs"
        ),
        // Loads stable-diffusion.cpp (the AI photo edits) at run time, if the
        // app was packaged with it; see Scripts/build-sdlib.sh.
        .target(
            name: "CSDBridge",
            path: "CSDBridge",
            exclude: ["LICENSE-stable-diffusion.cpp.txt"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "ImageThatCore",
            dependencies: ["CLibGocryptfs", "CSDBridge"],
            path: "ImageThat",
            exclude: ["BridgingHeader.h", "App/ImageThatApp.swift", "Resources/AppIcon.icns"],
            resources: [
                .process("Resources/Assets.xcassets")
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/build"]),
                .linkedLibrary("gocryptfs")
            ]
        ),
        .executableTarget(
            name: "ImageThat",
            dependencies: ["ImageThatCore", "CLibGocryptfs"],
            path: "ImageThatApp",
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/build"]),
                .linkedLibrary("gocryptfs")
            ]
        ),
        .executableTarget(
            name: "IntegrationTest",
            dependencies: ["ImageThatCore", "CLibGocryptfs"],
            path: "Tests",
            exclude: ["e2e_test.sh", "fixtures"],
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/build"]),
                .linkedLibrary("gocryptfs")
            ]
        )
    ]
)
