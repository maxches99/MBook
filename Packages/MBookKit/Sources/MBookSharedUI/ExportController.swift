import Foundation
import MBookExport
import MBookLibrary
import MBookOPDS
import Observation

/// Куда уходят заметки: папка хранилища Obsidian и страница Notion. Экспорт —
/// кнопкой или сам, когда закрывают книгу, если цитаты с прошлого раза менялись.
@MainActor
@Observable
public final class ExportController {
    public private(set) var obsidianFolderName: String?
    public private(set) var lastMessage: String?
    public private(set) var isExporting = false

    public var obsidianAuto: Bool {
        didSet { defaults.set(obsidianAuto, forKey: Keys.obsidianAuto) }
    }
    public var notionAuto: Bool {
        didSet { defaults.set(notionAuto, forKey: Keys.notionAuto) }
    }
    public var notionParent: String {
        didSet { defaults.set(notionParent, forKey: Keys.notionParent) }
    }
    public private(set) var hasNotionToken: Bool

    private let defaults: UserDefaults
    private let keychain = KeychainStore(service: "MBook.Notion")

    private enum Keys {
        static let obsidianFolder = "export.obsidianFolder"
        static let obsidianAuto = "export.obsidianAuto"
        static let notionAuto = "export.notionAuto"
        static let notionParent = "export.notionParent"
        static let notionPages = "export.notionPages"
        static let fingerprints = "export.fingerprints"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        obsidianAuto = defaults.bool(forKey: Keys.obsidianAuto)
        notionAuto = defaults.bool(forKey: Keys.notionAuto)
        notionParent = defaults.string(forKey: Keys.notionParent) ?? ""
        hasNotionToken = KeychainStore(service: "MBook.Notion").get(account: "token") != nil
        obsidianFolderName = resolveFolder()?.lastPathComponent
    }

    public var isObsidianReady: Bool { obsidianFolderName != nil }
    public var isNotionReady: Bool { hasNotionToken && NotionExporter.pageID(from: notionParent) != nil }

    // MARK: - Настройка

    public func chooseObsidianFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = []
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        defaults.set(try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil), forKey: Keys.obsidianFolder)
        obsidianFolderName = url.lastPathComponent
    }

    /// Токен интеграции — в Связку ключей, не в настройки.
    public func setNotionToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychain.delete(account: "token")
        } else {
            try? keychain.set(trimmed, account: "token")
        }
        hasNotionToken = !trimmed.isEmpty
    }

    private func resolveFolder() -> URL? {
        guard let data = defaults.data(forKey: Keys.obsidianFolder) else { return nil }
        var stale = false
        return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    // MARK: - Экспорт

    public enum Target { case obsidian, notion }

    /// Экспорт по кнопке.
    public func export(_ document: NotesDocument, to target: Target) async {
        isExporting = true
        defer { isExporting = false }
        do {
            switch target {
            case .obsidian:
                guard let folder = resolveFolder() else { throw ExportError.notConfigured(String(localized: "папка Obsidian")) }
                let accessed = folder.startAccessingSecurityScopedResource()
                defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
                let url = try ObsidianExporter.write(document, to: folder)
                lastMessage = String(localized: "Сохранено в Obsidian: \(url.lastPathComponent)")
            case .notion:
                guard let token = keychain.get(account: "token"), let parent = NotionExporter.pageID(from: notionParent) else {
                    throw ExportError.notConfigured("Notion")
                }
                var pages = defaults.dictionary(forKey: Keys.notionPages) as? [String: String] ?? [:]
                let key = document.record.id.uuidString
                pages[key] = try await NotionExporter(token: token).export(document, parentID: parent, replacing: pages[key])
                defaults.set(pages, forKey: Keys.notionPages)
                lastMessage = String(localized: "Страница в Notion обновлена.")
            }
            remember(document, target)
        } catch {
            lastMessage = error.localizedDescription
        }
    }

    /// Книгу закрыли: экспорт туда, где включён автоэкспорт, — если было что менять.
    public func autoExport(_ document: NotesDocument) async {
        guard !document.isEmpty else { return }
        if obsidianAuto, isObsidianReady, changed(document, .obsidian) { await export(document, to: .obsidian) }
        if notionAuto, isNotionReady, changed(document, .notion) { await export(document, to: .notion) }
    }

    private func changed(_ document: NotesDocument, _ target: Target) -> Bool {
        let prints = defaults.dictionary(forKey: Keys.fingerprints) as? [String: String] ?? [:]
        return prints[key(document, target)] != document.fingerprint
    }

    private func remember(_ document: NotesDocument, _ target: Target) {
        var prints = defaults.dictionary(forKey: Keys.fingerprints) as? [String: String] ?? [:]
        prints[key(document, target)] = document.fingerprint
        defaults.set(prints, forKey: Keys.fingerprints)
    }

    private func key(_ document: NotesDocument, _ target: Target) -> String {
        "\(document.record.id.uuidString)|\(target == .obsidian ? "o" : "n")"
    }

    enum ExportError: LocalizedError {
        case notConfigured(String)
        var errorDescription: String? {
            switch self {
            case .notConfigured(let what): String(localized: "Не настроено: \(what). Откройте «Настройки → Экспорт заметок».")
            }
        }
    }
}
