// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RafiDriveCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "RafiDriveCore", targets: ["RafiDriveCore"]),
    ],
    targets: [
        .target(
            name: "RafiDriveCore",
            path: "SharedCore",
            sources: [
                "EndpointValidator.swift",
                "FileNameSafety.swift",
                "UploadVerification.swift",
                "ControlPhrase.swift",
                "ControlRouting.swift",
                "ControlProfile.swift",
                "ControlRichResponse.swift",
            ]
        ),
        .testTarget(
            name: "RafiDriveCoreTests",
            dependencies: ["RafiDriveCore"],
            path: "RafiDriveCore/Tests"
        ),
    ]
)
