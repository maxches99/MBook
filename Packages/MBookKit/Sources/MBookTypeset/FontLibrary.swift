import CoreText
import Foundation

/// Свои шрифты читателя: TTF, OTF, TTC, скопированные в папку приложения и
/// зарегистрированные на процесс. После перезапуска регистрируются заново —
/// `registerInstalled()` вызывается при старте приложения.
public final class FontLibrary: @unchecked Sendable {
    public static let shared = FontLibrary()

    public enum FontError: LocalizedError {
        case notAFont(String)

        public var errorDescription: String? {
            switch self {
            case .notAFont(let name): String(localized: "«\(name)» — не шрифт или шрифт повреждён.")
            }
        }
    }

    public let directory: URL
    private let lock = NSLock()
    /// Семейство → файлы, в которых оно лежит.
    private var installed: [String: Set<URL>] = [:]
    private var registered = false

    public init(directory: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("MBook/Fonts", isDirectory: true)
    }

    public static let fileExtensions = ["ttf", "otf", "ttc", "otc"]

    /// Добавленные семейства по алфавиту.
    public var families: [String] {
        lock.lock()
        defer { lock.unlock() }
        return installed.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func contains(family: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return installed[family] != nil
    }

    /// Регистрирует всё, что лежит в папке шрифтов. Повторный вызов ничего не делает.
    public func registerInstalled() {
        lock.lock()
        let done = registered
        registered = true
        lock.unlock()
        guard !done else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where Self.fileExtensions.contains(file.pathExtension.lowercased()) {
            _ = register(file)
        }
    }

    /// Папку шрифтов подменили (восстановление резервной копии, ADR-095): снять
    /// регистрацию прежних файлов и зарегистрировать то, что лежит в папке сейчас.
    public func reloadInstalled() {
        lock.lock()
        let files = installed.values.reduce(into: Set<URL>()) { $0.formUnion($1) }
        lock.unlock()
        for file in files { unregister(file) }
        lock.lock()
        installed = [:]
        registered = false
        lock.unlock()
        registerInstalled()
    }

    /// Копирует шрифт к себе и регистрирует. Возвращает семейства из файла.
    @discardableResult
    public func install(from source: URL) throws -> [String] {
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(source as CFURL) as? [CTFontDescriptor],
              !descriptors.isEmpty else {
            throw FontError.notAFont(source.lastPathComponent)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) {
            unregister(target)
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.copyItem(at: source, to: target)
        return register(target)
    }

    /// Убирает семейство: снимает регистрацию и удаляет его файлы.
    public func remove(family: String) {
        lock.lock()
        let files = installed[family] ?? []
        lock.unlock()
        for file in files {
            unregister(file)
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func register(_ file: URL) -> [String] {
        let descriptors = (CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor]) ?? []
        let families = Set(descriptors.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String })
        guard !families.isEmpty else { return [] }
        var error: Unmanaged<CFError>?
        // Уже зарегистрирован (повторная установка того же файла) — не ошибка.
        _ = CTFontManagerRegisterFontsForURL(file as CFURL, .process, &error)
        lock.lock()
        for family in families { installed[family, default: []].insert(file) }
        lock.unlock()
        return families.sorted()
    }

    private func unregister(_ file: URL) {
        var error: Unmanaged<CFError>?
        _ = CTFontManagerUnregisterFontsForURL(file as CFURL, .process, &error)
        lock.lock()
        for family in installed.keys {
            installed[family]?.remove(file)
            if installed[family]?.isEmpty == true { installed[family] = nil }
        }
        lock.unlock()
    }
}
