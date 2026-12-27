// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Kestrel",
    platforms: [
        .macOS("15.4")
    ],
    products: [
        .executable(name: "KestrelApp", targets: ["KestrelApp"])
    ],
    targets: [
        .systemLibrary(
            name: "CKestrelCore",
            path: "Sources/CKestrelCore"
        ),
        .executableTarget(
            name: "KestrelApp",
            dependencies: ["CKestrelCore"],
            path: "Sources/KestrelApp",
            linkerSettings: [
                .unsafeFlags(["-Ltarget/release", "-lkestrel_core"]),
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("PDFKit"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Security"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedLibrary("c++"),
                .linkedLibrary("resolv"),
                .linkedLibrary("iconv"),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .testTarget(
            name: "KestrelAppTests",
            dependencies: ["KestrelApp"],
            path: "Tests/KestrelAppTests"
        )
    ]
)
