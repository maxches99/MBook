import Foundation
import MBookDictionary
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookSync
import UniformTypeIdentifiers

/// Свой файл MBook — не книга: тип, расширение, строка для карточки
/// «Поделиться → MBook» и что с ним делает приложение. Новый тип — одна запись
/// в `all`: расширение «Поделиться» и оба `importBooks` (iOS и Mac) берут его
/// отсюда.
public struct MBookFileType: Sendable {
    public let typeIdentifier: String
    public let fileExtension: String
    /// Строка карточки расширения по содержимому файла; бросает — файл не того
    /// типа, ошибка показывается в расширении. `nil` — общая «Добавлено в MBook».
    public let shareSummary: (@Sendable (_ data: Data, _ fileName: String) throws -> String)?
    /// Файл пришёл в приложение любым путём: входящие «Поделиться», «Открыть в…»,
    /// AirDrop, перетаскивание. Прочитать или скопировать сразу: входящие
    /// убираются, как только импорт вернулся.
    public let receive: @MainActor @Sendable (URL) -> Void

    /// Книга с заметками, `.mbookshare` (ADR-063): окно с вопросом, что взять.
    public static let notes = MBookFileType(
        typeIdentifier: SharePackage.typeIdentifier, fileExtension: SharePackage.fileExtension, shareSummary: nil,
        receive: { url in NotificationCenter.default.post(name: .sharePackageReceived, object: nil, userInfo: ["url": url]) }
    )

    /// Правила источников комиксов, `.mbookrules` (ADR-075): предпросмотр, добавить — по «Добавить».
    public static let rules = MBookFileType(
        typeIdentifier: RuleSourcePackage.typeIdentifier, fileExtension: RuleSourcePackage.fileExtension,
        shareSummary: { data, fileName in ShareIntake.rulesSummary(try RuleSourcePackage.parse(data), fileName: fileName) },
        receive: { url in RuleImportCenter.shared.receive(file: url) }
    )

    /// Профиль, `.mbookprofile` (ADR-074): слияние со своим и сводка «что добавилось».
    public static let profile = MBookFileType(
        typeIdentifier: ProfileArchive.typeIdentifier, fileExtension: ProfileArchive.fileExtension,
        shareSummary: { data, _ in ShareIntake.profileSummary(try ProfileArchive.read(data)) },
        receive: { url in NotificationCenter.default.post(name: .profileFileReceived, object: nil, userInfo: ["url": url]) }
    )

    public static let all: [MBookFileType] = [notes, rules, profile, backup]

    public static func matching(fileExtension ext: String) -> MBookFileType? {
        all.first { $0.fileExtension == ext.lowercased() }
    }

    public static func matching(typeIdentifier id: String) -> MBookFileType? {
        all.first { $0.typeIdentifier == id } ?? UTType(id)?.preferredFilenameExtension.flatMap(matching(fileExtension:))
    }

    /// В приложении: свой файл MBook — не на полку, а своему обработчику. `false` — это книга.
    @MainActor
    public static func receive(_ url: URL) -> Bool {
        guard let type = matching(fileExtension: url.pathExtension) else { return false }
        type.receive(url)
        return true
    }
}

extension MBookFileType: Equatable {
    public static func == (lhs: MBookFileType, rhs: MBookFileType) -> Bool { lhs.typeIdentifier == rhs.typeIdentifier }
}

/// Что расширение «Поделиться → MBook» (ADR-029) берёт файлом и под каким
/// именем кладёт во входящие. Приложение разбирает входящие по расширению
/// имени: книга — на полку, свои файлы MBook (`MBookFileType`) — своему обработчику.
///
/// Свои типы MBook приходят по-разному: под своим идентификатором, если система
/// знает тип приложения, а из почты и мессенджеров — как public.json,
/// public.zip или просто public.data с именем `….mbookrules`. Тогда тип
/// узнаётся по имени, а файл во входящих получает правильное расширение.
public enum ShareIntake {
    public enum Kind: Sendable, Equatable {
        case book
        case own(MBookFileType)
        /// Словарь StarDict или DSL (ADR-086): во входящие под своим именем — по
        /// расширениям приложение узнает части и соберёт словарь.
        case dictionary
    }

    static let bookTypes = ["org.idpf.epub-container", "ru.gribuser.fictionbook2", UTType.zip.identifier, UTType.xml.identifier]
    static let bookExtensions = ["epub", "fb2", "fbz", "zip"]

    /// Какой тип просить у поставщика: `nil` — здесь нет файла, который берёт MBook.
    /// `suggestedName` — имя, которое поставщик предлагает для файла.
    public static func type(among types: [String], suggestedName: String?) -> (identifier: String, kind: Kind)? {
        // Свой идентификатор — точнее всего.
        for id in types {
            if let own = MBookFileType.matching(typeIdentifier: id) { return (id, .own(own)) }
        }
        // Чужой тип, но имя своё: правила как public.json, книга с заметками как public.zip.
        if let ext = suggestedName.map({ ($0 as NSString).pathExtension }), let own = MBookFileType.matching(fileExtension: ext),
           let id = types.first(where: isPlainData) {
            return (id, .own(own))
        }
        // Словарь: части StarDict, DSL, архив словаря — приходят как public.data,
        // public.plain-text, public.tar-archive… Узнаём по имени.
        if let name = suggestedName, isDictionaryName(name),
           let id = types.first(where: { isPlainData($0) || UTType($0)?.conforms(to: .archive) == true }) {
            return (id, .dictionary)
        }
        let book = types.first { id in
            bookTypes.contains(id) || (isPlainData(id) && bookExtensions.contains(UTType(id)?.preferredFilenameExtension ?? ""))
        }
        return book.map { ($0, .book) }
    }

    /// Имя файла во входящих: у своих типов MBook — с их расширением, даже если
    /// система отдала копию под временным именем или с `.json`. `nil` — оставить как есть.
    public static func inboxName(for loaded: URL, kind: Kind, suggestedName: String?) -> String? {
        if kind == .dictionary {
            // «Mueller7.dict.dz» должен остаться им: по двойному расширению узнаётся часть.
            guard let name = suggestedName?.replacingOccurrences(of: "/", with: "-"), !name.isEmpty,
                  name != loaded.lastPathComponent else { return nil }
            return name
        }
        guard case .own(let own) = kind else { return nil }
        let ext = own.fileExtension
        if loaded.pathExtension.lowercased() == ext { return nil }
        let suggested = suggestedName.flatMap { $0.isEmpty ? nil : $0 }
        var base = (suggested ?? loaded.lastPathComponent) as NSString
        // «Набор.json» или «Набор.mbookrules.json» — расширение то, что надо.
        while !base.pathExtension.isEmpty, base.pathExtension.lowercased() != ext { base = base.deletingPathExtension as NSString }
        if base.pathExtension.lowercased() == ext { return (base as String).replacingOccurrences(of: "/", with: "-") }
        let name = (base as String).replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        return (name.isEmpty ? "MBook" : name) + "." + ext
    }

    /// Строка карточки расширения для своего файла MBook; `nil` — общая.
    public static func summary(of file: URL, kind: Kind, fileName: String) throws -> String? {
        if kind == .dictionary {
            return String(localized: "Словарь: \(fileName) — добавится в «Словари», когда вы откроете MBook.")
        }
        guard case .own(let own) = kind, let describe = own.shareSummary else { return nil }
        return try describe(Data(contentsOf: file), fileName)
    }

    /// Строка для карточки расширения: что за правила пришли.
    public static func rulesSummary(_ package: RuleSourcePackage, fileName: String) -> String {
        let sources = package.sources
        let title = package.title ?? (sources.count == 1 ? sources[0].title : (fileName as NSString).deletingPathExtension)
        return String(localized: "Правила источников: «\(title)», источников: \(sources.count) — откроются в MBook.")
    }

    /// Строка для карточки расширения: что в профиле.
    public static func profileSummary(_ profile: ProfileState) -> String {
        String(localized: "Профиль MBook: каталогов \(profile.catalogs.count), источников \(profile.ruleSources.count) — откроется в MBook.")
    }

    /// Имя файла словаря: часть StarDict или DSL; архив — если в имени есть
    /// «dict», «stardict», «dsl» или «lingvo» (FB2 в ZIP — книга, не словарь).
    static func isDictionaryName(_ name: String) -> Bool {
        if DictionaryFiles.part(of: name) != nil { return true }
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        guard ["tgz", "gz", "bz2", "tbz2", "xz", "7z", "tar"].contains(ext) || (ext == "zip" && !BookFormat.isBookFile(URL(fileURLWithPath: lower))) else {
            return false
        }
        return ["dict", "stardict", "dsl", "lingvo"].contains { lower.contains($0) }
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
