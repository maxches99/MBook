// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MBookKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MBookKit", targets: [
            "MBookDomain", "MBookFormatEPUB", "MBookFormatFB2",
            "MBookTypeset", "MBookLibrary", "MBookUI",
        ]),
    ],
    targets: [
        .target(name: "MBookDomain"),
        .target(name: "MBookXML", dependencies: ["MBookDomain"]),
        .target(name: "MBookFormatFB2", dependencies: ["MBookDomain", "MBookXML"]),
        .target(name: "MBookFormatEPUB", dependencies: ["MBookDomain", "MBookXML"]),
        .target(name: "MBookTypeset", dependencies: ["MBookDomain"]),
        .target(name: "MBookLibrary", dependencies: ["MBookDomain", "MBookFormatEPUB", "MBookFormatFB2"]),
        .target(name: "MBookUI", dependencies: ["MBookDomain", "MBookTypeset", "MBookLibrary"]),
        .executableTarget(name: "mbook-dump", dependencies: [
            "MBookDomain", "MBookFormatEPUB", "MBookFormatFB2", "MBookTypeset", "MBookLibrary",
        ]),
        .testTarget(name: "MBookKitTests", dependencies: [
            "MBookDomain", "MBookXML", "MBookFormatEPUB", "MBookFormatFB2", "MBookTypeset", "MBookLibrary",
        ]),
    ],
    swiftLanguageModes: [.v6]
)
