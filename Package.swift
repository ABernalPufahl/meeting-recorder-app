// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "meetrec",
    platforms: [.macOS("14.4")],
    targets: [
        .executableTarget(
            name: "meetrec",
            path: "Sources/meetrec",
            exclude: ["Info.plist"],
            linkerSettings: [
                // Embebe el Info.plist en el binario para que macOS muestre los
                // textos de uso al pedir los permisos de audio (TCC).
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/meetrec/Info.plist",
                ])
            ]
        ),
        .testTarget(
            name: "meetrecTests",
            dependencies: ["meetrec"],
            path: "Tests/meetrecTests"
        ),
    ]
)
