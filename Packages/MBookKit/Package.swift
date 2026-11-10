// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MBookKit",
    platforms: [.iOS(.v17), .macOS(.v14), .watchOS(.v10)],
    products: [
        .library(name: "MBookKit", targets: [
            "MBookDomain", "MBookFormatEPUB", "MBookFormatFB2",
            "MBookTypeset", "MBookLibrary", "MBookOPDS", "MBookSpeech", "MBookReader", "MBookSync", "MBookUpdates", "MBookExport", "MBookFormats", "MBookSharedUI", "MBookUI", "MBookMacUI",
            "MBookAudio", "MBookSearch", "MBookTransfer", "MBookOCR", "MBookWatchLink", "MBookDictionary",
        ]),
        // Расширения Quick Look (миниатюры и предпросмотр в «Файлах» и Finder) — только
        // разбор форматов: без вёрстки, библиотеки и UI, у расширений мало памяти (ADR-070).
        .library(name: "MBookGlance", targets: ["MBookFormats"]),
        // Приложение для часов и его виджеты — только снимок и сообщения, без
        // библиотеки и вёрстки: остальные модули под watchOS не собираются (ADR-093).
        .library(name: "MBookWatchLink", targets: ["MBookWatchLink"]),
    ],
    targets: [
        .target(name: "MBookDomain"),
        // Часы ↔ iPhone: снимок, команды пульта, ответы на слово дня, подписи (ADR-093).
        // Без зависимостей — собирается для watchOS.
        .target(name: "MBookWatchLink"),
        .target(name: "MBookXML", dependencies: ["MBookDomain"]),
        .target(name: "MBookFormatFB2", dependencies: ["MBookDomain", "MBookXML"]),
        .target(name: "MBookFormatEPUB", dependencies: ["MBookDomain", "MBookXML"]),
        // Словари переносов Ляна (TeX hyph-utf8) для типографской вёрстки (ADR-105).
        // Шрифты для лёгкого чтения (ADR-112): только OFL, что лежит в Resources/Fonts.
        .target(name: "MBookTypeset", dependencies: ["MBookDomain"], resources: [.copy("Resources/Hyphenation"), .copy("Resources/Fonts")]),
        // Системный libarchive (RAR, 7z, tar): в SDK iOS и macOS есть библиотека, но нет
        // заголовка — нужное подмножество объявлено в своём shim.h.
        .systemLibrary(name: "CLibArchive", path: "Sources/CLibArchive"),
        // DjVu: свой декодер (IFF, ZP, BZZ, JB2, IW44) — без внешних библиотек.
        .target(name: "MBookDjVu"),
        // TXT, HTML, Markdown, RTF, DOCX, ODT, MOBI/AZW3, CBZ, PDF, DjVu — в то же дерево документа.
        // И «взгляд» на книгу любого формата — сведения и обложка для Quick Look (ADR-070).
        .target(name: "MBookFormats", dependencies: [
            "MBookDomain", "MBookXML", "MBookFormatEPUB", "MBookFormatFB2", "CLibArchive", "MBookDjVu",
        ]),
        // Офлайн-словари StarDict и Lingvo DSL: свой индекс на диске, dictzip — системный zlib,
        // архивы — libarchive, основа слова — та же, что у «Кто это?» (ADR-086).
        .target(name: "MBookDictionary", dependencies: ["MBookTypeset", "CLibArchive"]),
        // Аудиокниги: метаданные и главы M4B/MP3 через AVFoundation.
        .target(name: "MBookAudio", dependencies: ["MBookDomain"]),
        // Вёрстка — ради текста глав: по нему места переносятся в новую нарезку FB2 (ADR-061).
        .target(name: "MBookLibrary", dependencies: ["MBookDomain", "MBookFormatEPUB", "MBookFormatFB2", "MBookFormats", "MBookAudio", "MBookTypeset", "MBookXML"]),
        .target(name: "MBookOPDS", dependencies: ["MBookDomain", "MBookXML", "MBookFormatEPUB"]),
        // Передача книг по Wi-Fi: свой HTTP-сервер на Network.framework (ADR-057).
        .target(name: "MBookTransfer", dependencies: ["MBookDomain", "MBookLibrary", "MBookDictionary"]),
        // Распознавание текста на сканах PDF и DjVu (Vision, на устройстве): очередь, кэш на диске (ADR-062).
        .target(name: "MBookOCR", dependencies: ["MBookDomain", "MBookLibrary", "MBookFormats", "MBookDjVu"]),
        // Поиск по всей библиотеке: индекс SQLite FTS5 (системный libsqlite3), цитаты и заметки.
        .target(name: "MBookSearch", dependencies: ["MBookDomain", "MBookTypeset", "MBookLibrary", "MBookFormats", "MBookOCR"]),
        // Чтение вслух: предложения главы и синтез речи, без UIKit — пригодится и на macOS.
        .target(name: "MBookSpeech", dependencies: ["MBookDomain", "MBookTypeset"]),
        // Проверка книги целиком — для прогона корпуса (mbook-dump --check) и тестов.
        .target(name: "MBookCheck", dependencies: ["MBookDomain", "MBookLibrary", "MBookTypeset", "MBookFormatEPUB"]),
        // Модель читалки, настройки и чтение вслух — общие для iOS и macOS.
        // Частотные списки слов для подсказок над строкой (ADR-065) — в Resources/WordFrequency,
        // словарь реалий русской классики (ADR-120) — в Resources/Realia.
        .target(name: "MBookReader", dependencies: [
            "MBookDomain", "MBookTypeset", "MBookLibrary", "MBookSpeech", "MBookFormatEPUB", "MBookExport",
            "MBookAudio", "MBookWatchLink",
        ], resources: [.copy("Resources/WordFrequency"), .copy("Resources/Realia")]),
        // SwiftUI-экраны, одинаковые на iPhone и Mac: каталоги OPDS, загрузки, статистика.
        // Синхронизация места чтения и цитат между устройствами. И профиля (ADR-074):
        // каталоги, источники, подписки, пресеты — отсюда зависимость от их хранилищ.
        .target(name: "MBookSync", dependencies: ["MBookDomain", "MBookLibrary", "MBookOPDS", "MBookUpdates", "MBookTypeset", "MBookFormats"]),
        // Обновления: книги по их источнику, подписки на разделы каталогов, ленты RSS/Atom (ADR-067).
        .target(name: "MBookUpdates", dependencies: ["MBookDomain", "MBookLibrary", "MBookOPDS", "MBookXML", "MBookFormats"]),
        // Экспорт заметок: Obsidian (файл в папке хранилища), Notion (API).
        .target(name: "MBookExport", dependencies: ["MBookDomain", "MBookLibrary"]),
        .target(name: "MBookSharedUI", dependencies: [
            "MBookDomain", "MBookLibrary", "MBookOPDS", "MBookSync", "MBookTypeset", "MBookUpdates", "MBookExport",
            "MBookReader", "MBookFormats", "MBookAudio", "MBookDjVu", "MBookFormatEPUB", "MBookSearch", "MBookSpeech", "MBookOCR",
            "MBookXML", "MBookDictionary",
        ]),
        .target(name: "MBookUI", dependencies: [
            "MBookDomain", "MBookTypeset", "MBookLibrary", "MBookOPDS", "MBookSpeech", "MBookFormatEPUB", "MBookReader",
            "MBookSharedUI", "MBookAudio", "MBookSearch", "MBookTransfer", "MBookDictionary",
        ]),
        // Приложение для Mac: AppKit и SwiftUI поверх того же движка.
        .target(name: "MBookMacUI", dependencies: [
            "MBookDomain", "MBookTypeset", "MBookLibrary", "MBookSpeech", "MBookFormatEPUB", "MBookReader",
            "MBookOPDS", "MBookSharedUI", "MBookAudio", "MBookSearch", "MBookDictionary",
        ]),
        .executableTarget(name: "mbook-dump", dependencies: [
            "MBookDomain", "MBookXML", "MBookFormatEPUB", "MBookFormatFB2", "MBookTypeset", "MBookLibrary", "MBookOPDS",
            "MBookCheck", "MBookSearch", "MBookFormats", "MBookOCR", "MBookUpdates",
        ]),
        .testTarget(name: "MBookKitTests", dependencies: [
            "MBookDomain", "MBookXML", "MBookFormatEPUB", "MBookFormatFB2", "MBookTypeset", "MBookLibrary",
            "MBookOPDS", "MBookCheck", "MBookSpeech", "MBookMacUI", "MBookSync", "MBookReader", "MBookUpdates", "MBookSharedUI", "MBookExport", "MBookFormats",
            "CLibArchive", "MBookAudio", "MBookDjVu", "MBookSearch", "MBookUI", "MBookTransfer", "MBookOCR",
            "MBookWatchLink", "MBookDictionary",
        ], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
