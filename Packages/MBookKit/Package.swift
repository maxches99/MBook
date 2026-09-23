// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MBookKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MBookKit", targets: [
            "MBookDomain", "MBookFormatEPUB", "MBookFormatFB2",
            "MBookTypeset", "MBookLibrary", "MBookOPDS", "MBookSpeech", "MBookReader", "MBookUI", "MBookMacUI",
        ]),
    ],
    targets: [
        .target(name: "MBookDomain"),
        .target(name: "MBookXML", dependencies: ["MBookDomain"]),
        .target(name: "MBookFormatFB2", dependencies: ["MBookDomain", "MBookXML"]),
        .target(name: "MBookFormatEPUB", dependencies: ["MBookDomain", "MBookXML"]),
        .target(name: "MBookTypeset", dependencies: ["MBookDomain"]),
        .target(name: "MBookLibrary", dependencies: ["MBookDomain", "MBookFormatEPUB", "MBookFormatFB2"]),
        .target(name: "MBookOPDS", dependencies: ["MBookDomain", "MBookXML"]),
        // Чтение вслух: предложения главы и синтез речи, без UIKit — пригодится и на macOS.
        .target(name: "MBookSpeech", dependencies: ["MBookDomain", "MBookTypeset"]),
        // Проверка книги целиком — для прогона корпуса (mbook-dump --check) и тестов.
        .target(name: "MBookCheck", dependencies: ["MBookDomain", "MBookLibrary", "MBookTypeset", "MBookFormatEPUB"]),
        // Модель читалки, настройки и чтение вслух — общие для iOS и macOS.
        .target(name: "MBookReader", dependencies: [
            "MBookDomain", "MBookTypeset", "MBookLibrary", "MBookSpeech", "MBookFormatEPUB",
        ]),
        .target(name: "MBookUI", dependencies: [
            "MBookDomain", "MBookTypeset", "MBookLibrary", "MBookOPDS", "MBookSpeech", "MBookFormatEPUB", "MBookReader",
        ]),
        // Приложение для Mac: AppKit и SwiftUI поверх того же движка.
        .target(name: "MBookMacUI", dependencies: [
            "MBookDomain", "MBookTypeset", "MBookLibrary", "MBookSpeech", "MBookFormatEPUB", "MBookReader",
        ]),
        .executableTarget(name: "mbook-dump", dependencies: [
            "MBookDomain", "MBookXML", "MBookFormatEPUB", "MBookFormatFB2", "MBookTypeset", "MBookLibrary", "MBookOPDS",
            "MBookCheck",
        ]),
        .testTarget(name: "MBookKitTests", dependencies: [
            "MBookDomain", "MBookXML", "MBookFormatEPUB", "MBookFormatFB2", "MBookTypeset", "MBookLibrary",
            "MBookOPDS", "MBookCheck", "MBookSpeech", "MBookMacUI",
        ], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
