// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Retorno",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Retorno", targets: ["Retorno"])
    ],
    targets: [
        .executableTarget(
            name: "Retorno",
            path: "Sources/Retorno",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
