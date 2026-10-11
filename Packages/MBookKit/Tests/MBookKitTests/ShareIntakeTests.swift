import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSharedUI
import MBookSync

/// «Поделиться → MBook»: какой файл расширение берёт и под каким именем кладёт во входящие.
@Suite("Поделиться → MBook: файлы")
struct ShareIntakeTests {
    private func kind(_ types: [String], _ name: String? = nil) -> ShareIntake.Kind? {
        ShareIntake.type(among: types, suggestedName: name)?.kind
    }

    @Test("Свои типы MBook — по идентификатору")
    func ownTypes() {
        #expect(kind([RuleSourcePackage.typeIdentifier, UTType.json.identifier]) == .own(.rules))
        #expect(kind([SharePackage.typeIdentifier]) == .own(.notes))
        #expect(ShareIntake.type(among: [UTType.json.identifier, RuleSourcePackage.typeIdentifier], suggestedName: nil)?
            .identifier == RuleSourcePackage.typeIdentifier, "свой тип точнее чужого")
    }

    @Test("Правила и книга с заметками под чужим типом — по имени")
    func byName() {
        #expect(kind([UTType.json.identifier], "Набор.mbookrules") == .own(.rules))
        #expect(kind([UTType.data.identifier], "набор.MBOOKRULES") == .own(.rules))
        #expect(kind([UTType.zip.identifier], "Книга.mbookshare") == .own(.notes))
        #expect(kind([UTType.data.identifier], "Книга.mbookshare") == .own(.notes))
        // Ссылка с таким именем — не файл.
        #expect(kind([UTType.url.identifier], "Набор.mbookrules") == nil)
    }

    @Test("Книги — как раньше, прочее не берётся")
    func books() {
        #expect(kind(["org.idpf.epub-container"]) == .book)
        #expect(kind(["ru.gribuser.fictionbook2"]) == .book)
        #expect(kind([UTType.zip.identifier], "book.fb2.zip") == .book)
        #expect(kind([UTType.json.identifier], "data.json") == nil)
        #expect(kind([UTType.data.identifier], nil) == nil)
        #expect(kind([UTType.url.identifier]) == nil)
    }

    @Test("Имя во входящих: своё расширение, даже если копия пришла с другим")
    func inboxName() {
        let tmp = URL(fileURLWithPath: "/tmp/x")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Набор.mbookrules"), kind: .own(.rules), suggestedName: nil) == nil)
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Набор.json"), kind: .own(.rules), suggestedName: "Набор.mbookrules")
            == "Набор.mbookrules")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("A1B2.tmp"), kind: .own(.rules), suggestedName: "Набор") == "Набор.mbookrules")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Набор.mbookrules.json"), kind: .own(.rules), suggestedName: nil)
            == "Набор.mbookrules")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Книга.zip"), kind: .own(.notes), suggestedName: "a/b.mbookshare")
            == "a-b.mbookshare")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("book.json"), kind: .book, suggestedName: "x.epub") == nil)
    }

    @Test("Профиль (ADR-074): по типу и по имени при public.json и public.data; сводка для карточки")
    func profile() throws {
        #expect(kind([ProfileArchive.typeIdentifier, UTType.json.identifier]) == .own(.profile))
        #expect(kind([UTType.json.identifier], "MBook — профиль.mbookprofile") == .own(.profile))
        #expect(kind([UTType.data.identifier], "профиль.MBOOKPROFILE") == .own(.profile))
        #expect(MBookFileType.matching(fileExtension: "mbookprofile") == .profile)
        let tmp = URL(fileURLWithPath: "/tmp/x")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("профиль.json"), kind: .own(.profile), suggestedName: "профиль.mbookprofile")
            == "профиль.mbookprofile")

        var state = ProfileState(deviceID: "phone", deviceName: "iPhone")
        state.catalogs = [OPDSCatalog(title: "Calibre", url: URL(string: "https://calibre.example/opds")!)]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("share-profile-\(UUID().uuidString).mbookprofile")
        defer { try? FileManager.default.removeItem(at: file) }
        try state.encoded().write(to: file)
        let summary = try #require(try ShareIntake.summary(of: file, kind: .own(.profile), fileName: file.lastPathComponent))
        #expect(summary.contains("1"))
        // Не профиль — ошибка в карточке, а не «пустой профиль».
        try Data(RuleSourceTests.rulesJSON.utf8).write(to: file)
        #expect(throws: ProfileError.self) { try ShareIntake.summary(of: file, kind: .own(.profile), fileName: "x.mbookprofile") }
    }

    @Test("Правила из «Поделиться» доходят до приложения как файл правил")
    func rulesReachTheApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-intake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // Система отдала копию правил с расширением .json.
        let loaded = root.appendingPathComponent("loaded/Набор.json")
        try FileManager.default.createDirectory(at: loaded.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(RuleSourceTests.rulesJSON.utf8).write(to: loaded)
        let inbox = root.appendingPathComponent("Inbox")
        try SharedInbox.add(shared: loaded, kind: .own(.rules), suggestedName: "Набор.mbookrules", in: inbox)

        let items = SharedInbox.pending(in: inbox)
        #expect(items.count == 1)
        guard case .file(let file)? = items.first else { Issue.record("во входящих нет файла"); return }
        // По этому признаку приложение отправляет файл в предпросмотр правил, а не на полку.
        #expect(RuleSourcePackage.isPackage(file))
        let package = try RuleSourcePackage.parse(Data(contentsOf: file))
        #expect(package.sources.count == 1)
        #expect(ShareIntake.rulesSummary(package, fileName: "Набор.mbookrules").contains(package.sources[0].title))
        SharedInbox.remove(items[0], in: inbox)
        #expect(SharedInbox.pending(in: inbox).isEmpty)
    }

    @Test("Таблица своих файлов MBook: по расширению и идентификатору, книги мимо")
    @MainActor
    func ownFileTable() throws {
        #expect(MBookFileType.matching(fileExtension: "MBOOKRULES") == .rules)
        #expect(MBookFileType.matching(fileExtension: "mbookshare") == .notes)
        #expect(MBookFileType.matching(fileExtension: "epub") == nil)
        #expect(MBookFileType.matching(typeIdentifier: RuleSourcePackage.typeIdentifier) == .rules)
        #expect(!MBookFileType.receive(URL(fileURLWithPath: "/tmp/book.fb2")), "книга идёт на полку")
        // Книга с заметками — общая карточка, правила — со сводкой; не правила — ошибка в расширении.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("intake-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{}".utf8).write(to: file)
        #expect(try ShareIntake.summary(of: file, kind: .own(.notes), fileName: "x") == nil)
        #expect(throws: (any Error).self) { try ShareIntake.summary(of: file, kind: .own(.rules), fileName: "x") }
    }

    @Test("Карточка: название набора и число источников")
    func summary() {
        let package = RuleSourcePackage(title: "Комиксы", entries: [
            .init(id: 0, rules: RuleSourceTests.rules, problem: nil, label: "a"),
            .init(id: 1, rules: nil, problem: "сломано", label: "b"),
        ])
        let text = ShareIntake.rulesSummary(package, fileName: "x.mbookrules")
        #expect(text.contains("Комиксы"))
        #expect(text.contains("1"))
    }
}
