// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RangeCommander",
    defaultLocalization: "en",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "RangeCommander", targets: ["RangeCommander"]),
        .library(name: "LibArchiveBridge", targets: ["LibArchiveBridge"]),
        .library(name: "LibCurlBridge", targets: ["LibCurlBridge"]),
        .library(name: "LibSSH2Bridge", targets: ["LibSSH2Bridge"]),
        .library(name: "VectorscanBridge", targets: ["VectorscanBridge"])
    ],
    dependencies: [
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts.git", exact: "3.1.0"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", .upToNextMinor(from: "0.9.20"))
    ],
    targets: [
        .binaryTarget(
            name: "LibArchiveBinary",
            path: "ThirdParty/LibArchive/LibArchive.xcframework"
        ),
        .binaryTarget(
            name: "LibCurlBinary",
            path: "ThirdParty/LibCurl/CurlLib.xcframework"
        ),
        .binaryTarget(
            name: "LibSSH2Binary",
            path: "ThirdParty/LibSSH2/LibSSH2.xcframework"
        ),
        .target(
            name: "LibSSH2Bridge",
            dependencies: ["LibSSH2Binary"],
            path: "Sources/LibSSH2Bridge",
            publicHeadersPath: "include"
        ),
        .binaryTarget(
            name: "VectorscanBinary",
            path: "ThirdParty/Vectorscan/Vectorscan.xcframework"
        ),
        .target(
            name: "LibArchiveBridge",
            dependencies: ["LibArchiveBinary"],
            path: "Sources/LibArchiveBridge",
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("z"), .linkedLibrary("bz2")]
        ),
        .target(
            name: "LibCurlBridge",
            dependencies: ["LibCurlBinary"],
            path: "Sources/LibCurlBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .target(
            name: "VectorscanBridge",
            dependencies: ["VectorscanBinary"],
            path: "Sources/VectorscanBridge",
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .executableTarget(
            name: "RangeCommander",
            dependencies: [
                "LibArchiveBridge",
                "LibCurlBridge",
                "LibSSH2Bridge",
                "VectorscanBridge",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/RangeCommander",
            resources: [.process("Resources")]
        ),
        // Test-only: keeps every test away from the real Trash. Not part of the app.
        .target(
            name: "TestTrashGuard",
            path: "Tests/TestTrashGuard",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("Foundation")]
        ),
        .testTarget(
            name: "RangeCommanderTests",
            dependencies: [
                "RangeCommander",
                "TestTrashGuard",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                "LibArchiveBridge",
                "LibCurlBridge",
                "LibSSH2Bridge",
                "VectorscanBridge",
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ],
            path: "Tests/RangeCommanderTests",
            resources: [
                .copy("Fixtures/tiny.tar"),
                .copy("Fixtures/tiny.tar.gz"),
                .copy("Fixtures/libarchive-rar4.rar"),
                .copy("Fixtures/libarchive-rar5-stored.rar"),
                .copy("Fixtures/libarchive-7zip-copy.7z"),
                .copy("Fixtures/libarchive-zip-traditional-encryption.zip"),
                .copy("Fixtures/libarchive-zip-winzip-aes256.zip"),
                .copy("Fixtures/libarchive-7zip-encryption.7z"),
                .copy("Fixtures/libarchive-rar5-encrypted.rar"),
                .copy("Fixtures/libarchive-zip-strong-encryption-partially.zip"),
                .copy("Fixtures/libarchive-zip-strong-encryption-header.zip"),
                .copy("Fixtures/README.md"),
                .copy("Fixtures/FTP"),
                .copy("Fixtures/SFTP")
            ]
        )
    ]
)
