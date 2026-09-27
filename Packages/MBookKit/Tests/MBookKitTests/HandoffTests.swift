import Foundation
import MBookDomain
import MBookLibrary
import Testing
@testable import MBookSharedUI

@Suite("Handoff")
struct HandoffTests {
    static let payload = ReadingHandoff.Payload(
        bookID: UUID(), bookHash: String(repeating: "ab", count: 32), title: "Мастер и Маргарита",
        locator: ReadingLocator(spineIndex: 7, characterOffset: 1234, elementID: "ch7", progression: 0.54)
    )

    @Test("userInfo: только типы списка свойств, туда и обратно без потерь")
    func roundTrip() throws {
        let info = ReadingHandoff.userInfo(Self.payload)
        // Handoff передаёт userInfo как список свойств — проверяем, что он им является.
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        let back = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(ReadingHandoff.payload(from: back) == Self.payload)
    }

    @Test("Через NSUserActivity: тип, заголовок, обязательные ключи")
    func activity() {
        let activity = NSUserActivity(activityType: ReadingHandoff.activityType)
        ReadingHandoff.update(activity, with: Self.payload)
        #expect(activity.activityType == "com.maxchesnikov.mbook.reading")
        #expect(activity.title == "Мастер и Маргарита")
        #expect(activity.isEligibleForHandoff)
        #expect(activity.requiredUserInfoKeys == ["bookHash", "locator"])
        #expect(ReadingHandoff.payload(from: activity.userInfo) == Self.payload)
    }

    @Test("Без хеша или места — не разбирается")
    func broken() {
        var info = ReadingHandoff.userInfo(Self.payload)
        info["locator"] = Data("мусор".utf8)
        #expect(ReadingHandoff.payload(from: info) == nil)
        #expect(ReadingHandoff.payload(from: ["bookHash": "x"]) == nil)
        #expect(ReadingHandoff.payload(from: nil) == nil)
    }

    @Test("Книга находится по хешу файла, а не по id; нет книги — понятное сообщение")
    func resolve() {
        let same = BookRecord(title: "Мастер и Маргарита", authors: [], format: .epub, fileName: "original.epub",
                              fileSize: 1, contentHash: Self.payload.bookHash, hasCover: false)
        let other = BookRecord(id: Self.payload.bookID, title: "Другая", authors: [], format: .fb2, fileName: "original.fb2",
                               fileSize: 1, contentHash: "ff", hasCover: false)
        #expect(ReadingHandoff.book(for: Self.payload, in: [other, same])?.id == same.id)
        // Хеша нет, id совпал — та же библиотека.
        #expect(ReadingHandoff.book(for: Self.payload, in: [other])?.id == other.id)
        #expect(ReadingHandoff.book(for: Self.payload, in: []) == nil)
        #expect(ReadingHandoff.missingMessage(Self.payload).contains("«Мастер и Маргарита»"))
    }

    @MainActor
    @Test("Переход из Handoff забирает только читалка этой книги")
    func router() {
        let router = IntentRouter()
        let id = UUID()
        router.handoff = HandoffJump(bookID: id, locator: Self.payload.locator)
        #expect(router.takeHandoff(for: UUID()) == nil)
        #expect(router.takeHandoff(for: id)?.locator == Self.payload.locator)
        #expect(router.handoff == nil)
    }
}
