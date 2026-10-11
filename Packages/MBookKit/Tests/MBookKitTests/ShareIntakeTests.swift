import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSharedUI

/// «Поделиться → MBook»: какой файл расширение берёт и под каким именем кладёт во входящие.
@Suite("Поделиться → MBook: файлы")
struct ShareIntakeTests {
    private func kind(_ types: [String], _ name: String? = nil) -> ShareIntake.Kind? {
        ShareIntake.type(among: types, suggestedName: name)?.kind
    }

    @Test("Свои типы MBook — по идентификатору")
    func ownTypes() {
        #expect(kind([RuleSourcePackage.typeIdentifier, UTType.json.identifier]) == .rules)
        #expect(kind([SharePackage.typeIdentifier]) == .notes)
        #expect(ShareIntake.type(among: [UTType.json.identifier, RuleSourcePackage.typeIdentifier], suggestedName: nil)?
            .identifier == RuleSourcePackage.typeIdentifier, "свой тип точнее чужого")
    }

    @Test("Правила и книга с заметками под чужим типом — по имени")
    func byName() {
        #expect(kind([UTType.json.identifier], "Набор.mbookrules") == .rules)
        #expect(kind([UTType.data.identifier], "набор.MBOOKRULES") == .rules)
        #expect(kind([UTType.zip.identifier], "Книга.mbookshare") == .notes)
        #expect(kind([UTType.data.identifier], "Книга.mbookshare") == .notes)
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
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Набор.mbookrules"), kind: .rules, suggestedName: nil) == nil)
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Набор.json"), kind: .rules, suggestedName: "Набор.mbookrules")
            == "Набор.mbookrules")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("A1B2.tmp"), kind: .rules, suggestedName: "Набор") == "Набор.mbookrules")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Набор.mbookrules.json"), kind: .rules, suggestedName: nil)
            == "Набор.mbookrules")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("Книга.zip"), kind: .notes, suggestedName: "a/b.mbookshare")
            == "a-b.mbookshare")
        #expect(ShareIntake.inboxName(for: tmp.appendingPathComponent("book.json"), kind: .book, suggestedName: "x.epub") == nil)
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
        try SharedInbox.add(shared: loaded, kind: .rules, suggestedName: "Набор.mbookrules", in: inbox)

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
