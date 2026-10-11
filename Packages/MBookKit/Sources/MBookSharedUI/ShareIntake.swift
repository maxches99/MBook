import Foundation
import MBookLibrary
import MBookOPDS
import UniformTypeIdentifiers

/// Что расширение «Поделиться → MBook» (ADR-029) берёт файлом и под каким
/// именем кладёт во входящие. Приложение разбирает входящие по расширению
/// имени: книга — на полку, `.mbookshare` — в окно «книга с заметками»
/// (ADR-063), `.mbookrules` — в предпросмотр правил (ADR-075).
///
/// Свои типы MBook приходят по-разному: под своим идентификатором, если система
/// знает тип приложения, а из почты и мессенджеров — как public.json,
/// public.zip или просто public.data с именем `….mbookrules`. Тогда тип
/// узнаётся по имени, а файл во входящих получает правильное расширение.
public enum ShareIntake {
    public enum Kind: Sendable, Equatable {
        case book
        /// Книга с заметками, `.mbookshare` (ADR-063).
        case notes
        /// Правила источников комиксов, `.mbookrules` (ADR-075).
        case rules
    }

    static let bookTypes = ["org.idpf.epub-container", "ru.gribuser.fictionbook2", UTType.zip.identifier, UTType.xml.identifier]
    static let bookExtensions = ["epub", "fb2", "fbz", "zip"]

    /// Свой тип MBook по расширению имени.
    static func kind(fileExtension: String) -> Kind? {
        switch fileExtension.lowercased() {
        case RuleSourcePackage.fileExtension: .rules
        case SharePackage.fileExtension: .notes
        default: nil
        }
    }

    /// Какой тип просить у поставщика: `nil` — здесь нет файла, который берёт MBook.
    /// `suggestedName` — имя, которое поставщик предлагает для файла.
    public static func type(among types: [String], suggestedName: String?) -> (identifier: String, kind: Kind)? {
        // Свой идентификатор — точнее всего.
        for id in types {
            if id == RuleSourcePackage.typeIdentifier { return (id, .rules) }
            if id == SharePackage.typeIdentifier { return (id, .notes) }
            if let ext = UTType(id)?.preferredFilenameExtension, let kind = kind(fileExtension: ext) { return (id, kind) }
        }
        // Чужой тип, но имя своё: правила как public.json, книга с заметками как public.zip.
        if let ext = suggestedName.map({ ($0 as NSString).pathExtension }), let kind = kind(fileExtension: ext),
           let id = types.first(where: isPlainData) {
            return (id, kind)
        }
        let book = types.first { id in
            bookTypes.contains(id) || (isPlainData(id) && bookExtensions.contains(UTType(id)?.preferredFilenameExtension ?? ""))
        }
        return book.map { ($0, .book) }
    }

    /// Имя файла во входящих: у своих типов MBook — с их расширением, даже если
    /// система отдала копию под временным именем или с `.json`. `nil` — оставить как есть.
    public static func inboxName(for loaded: URL, kind: Kind, suggestedName: String?) -> String? {
        let ext: String
        switch kind {
        case .book: return nil
        case .rules: ext = RuleSourcePackage.fileExtension
        case .notes: ext = SharePackage.fileExtension
        }
        if loaded.pathExtension.lowercased() == ext { return nil }
        let suggested = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
        var base = (suggested ?? loaded.lastPathComponent) as NSString
        // «Набор.json» или «Набор.mbookrules.json» — расширение то, что надо.
        while !base.pathExtension.isEmpty, base.pathExtension.lowercased() != ext { base = base.deletingPathExtension as NSString }
        if base.pathExtension.lowercased() == ext { return (base as String).replacingOccurrences(of: "/", with: "-") }
        let name = (base as String).replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        return (name.isEmpty ? "MBook" : name) + "." + ext
    }

    /// Строка для карточки расширения: что за правила пришли.
    public static func rulesSummary(_ package: RuleSourcePackage, fileName: String) -> String {
        let sources = package.sources
        let title = package.title ?? (sources.count == 1 ? sources[0].title : (fileName as NSString).deletingPathExtension)
        return String(localized: "Правила источников: «\(title)», источников: \(sources.count) — откроются в MBook.")
    }

    private static func isPlainData(_ id: String) -> Bool {
        guard let type = UTType(id) else { return false }
        return type.conforms(to: .data) && !type.conforms(to: .url)
    }
}

extension SharedInbox {
    /// Файл «Поделиться» во входящие: свои типы MBook — под своим расширением.
    public static func add(shared file: URL, kind: ShareIntake.Kind, suggestedName: String?, in root: URL? = directory) throws {
        try add(file: file, named: ShareIntake.inboxName(for: file, kind: kind, suggestedName: suggestedName), in: root)
    }
}
