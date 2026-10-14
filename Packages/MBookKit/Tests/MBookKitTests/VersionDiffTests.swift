import Foundation
import Testing
@testable import MBookLibrary

@Suite("Что изменилось в новой версии: сравнение по абзацам")
struct VersionDiffTests {
    /// Абзац «настоящего» текста: слова по кругу из словаря, у разных номеров — разные.
    static func paragraph(_ number: Int, words count: Int = 40) -> String {
        let vocabulary = ["дорога", "вечер", "письмо", "окно", "сад", "река", "мост", "город", "свет", "тень",
                          "голос", "дверь", "ветер", "снег", "поле", "лес", "дом", "стол", "книга", "лампа",
                          "утро", "ночь", "звезда", "море", "берег", "камень", "трава", "птица", "огонь", "дождь",
                          "она", "сказал", "тихо", "долго", "вдруг", "снова", "очень", "никогда", "всегда", "рядом"]
        var state = UInt64(number &* 7919 &+ 17)
        var words: [String] = []
        for index in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            var word = vocabulary[Int((state >> 33) % UInt64(vocabulary.count))]
            if index == 0 { word = word.prefix(1).uppercased() + word.dropFirst() }
            words.append(word)
            if index % 9 == 8, index < count - 1 { words[words.count - 1] += "," }
        }
        return words.joined(separator: " ") + "."
    }

    /// Глава из абзацев с номерами `numbers`.
    static func chapter(_ title: String, _ numbers: [Int]) -> VersionChapterInput {
        VersionChapterInput(title: title, text: ([title] + numbers.map { paragraph($0) }).joined(separator: "\n"))
    }

    static func compare(_ old: [VersionChapterInput], _ new: [VersionChapterInput]) -> VersionComparison {
        VersionComparer.compare(old: old, new: new, oldHash: "old", newHash: "new")
    }

    // MARK: - Нормализация

    @Test("Шум не правка: пробелы, неразрывные пробелы, кавычки, тире, «ё», мягкие переносы; регистр — правка")
    func normalization() {
        let base = "«Ёлка, — сказала она, — стоит в саду». Пере\u{AD}нос  и  всё…"
        let noisy = "\u{201E}Елка,\u{00A0}\u{2013} сказала  она,\u{2009}\u{2014} стоит в саду\u{201C}. Перенос и\tвсе..."
        #expect(VersionText.key(base) == VersionText.key(noisy))
        #expect(VersionText.key(base) != VersionText.key(base.replacingOccurrences(of: "сказала", with: "Сказала")))
        #expect(VersionText.key(base) != VersionText.key(base.replacingOccurrences(of: "саду", with: "лесу")))
        #expect(VersionText.normalized(" Ёж  —\u{00A0}«да» ") == "Еж - \"да\"")
    }

    @Test("Абзацы — по переводам строк, пустые и из одной картинки не считаются, смещения — UTF-16")
    func paragraphs() {
        let text = "Первый абзац.\n\n\u{FFFC}\n  Второй 😀 абзац.  \n"
        let units = Array(text.utf16)
        let paragraphs = VersionText.paragraphs(units)
        #expect(paragraphs.count == 2)
        let second = (text as NSString).substring(with: NSRange(location: paragraphs[1].start, length: paragraphs[1].length))
        #expect(second == "Второй 😀 абзац.")
        #expect(paragraphs[1].words == 3)
    }

    // MARK: - Последовательности

    @Test("Общая подпоследовательность: длина как у динамики, пары по возрастанию, равные элементы")
    func lcs() {
        var state: UInt64 = 42
        func next(_ bound: UInt64) -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (state >> 33) % bound
        }
        for _ in 0..<200 {
            let a = (0..<Int(next(30))).map { _ in next(6) }
            let b = (0..<Int(next(30))).map { _ in next(6) }
            let pairs = SequenceDiff.matches(a, b)
            // Эталон — квадратичная динамика.
            var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
            for (i, j) in pairs { #expect(a[i] == b[j]) }
            for index in pairs.indices.dropFirst() {
                #expect(pairs[index].0 > pairs[index - 1].0 && pairs[index].1 > pairs[index - 1].1)
            }
            // Patience — эвристика: на сплошных повторах может уступить, но не вдвое;
            // Myers без опор — точен.
            #expect(Double(pairs.count) >= Double(table[0][0]) * 0.6)
            #expect(pairs.count <= table[0][0])
            var exact: [(Int, Int)] = []
            SequenceDiff.myers(a, 0..<a.count, b, 0..<b.count, into: &exact)
            #expect(exact.count == table[0][0])
            for (i, j) in exact { #expect(a[i] == b[j]) }
        }
    }

    @Test("Myers без опор находит кратчайшую правку")
    func myersExact() {
        let a: [UInt64] = [1, 2, 3, 1, 2, 2, 1]
        let b: [UInt64] = [3, 2, 1, 2, 1, 3]
        var pairs: [(Int, Int)] = []
        SequenceDiff.myers(a, 0..<a.count, b, 0..<b.count, into: &pairs)
        #expect(pairs.count == 4)
        for (i, j) in pairs { #expect(a[i] == b[j]) }
    }

    @Test("Переписанная целиком огромная глава не выравнивается до бесконечности")
    func hugeRewrite() {
        let old = (0..<3000).map { UInt64($0) }
        let new = (0..<3000).map { UInt64($0 + 1_000_000) }
        let start = Date()
        #expect(SequenceDiff.matches(old, new).isEmpty)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    // MARK: - Главы

    @Test("Вставка главы в середину: «Глава 3» прежней — это «Глава 4» новой, а не новая «Глава 3»")
    func insertedChapter() {
        let old = [Self.chapter("Глава 1", [1, 2, 3]), Self.chapter("Глава 2", [4, 5, 6]), Self.chapter("Глава 3", [7, 8, 9])]
        let new = [Self.chapter("Глава 1", [1, 2, 3]), Self.chapter("Глава 2", [100, 101, 102]),
                   Self.chapter("Глава 3", [4, 5, 6]), Self.chapter("Глава 4", [7, 8, 9])]
        let result = Self.compare(old, new)
        #expect(result.chapterMap == [0, 2, 3])
        #expect(result.diff.stats.addedChapters == 1)
        #expect(result.diff.chapters.first { $0.kind == .added }?.spine == 1)
        #expect(result.diff.stats.movedChapters == 0)
        // Переименованы (номер в заголовке сдвинулся), но текст тот же.
        #expect(result.diff.stats.modifiedParagraphs == 0)
        #expect(result.diff.headline(russian: true).hasPrefix("+1 глава"))
    }

    @Test("Перестановка глав: сопоставлены по тексту, одна помечена переставленной")
    func reordered() {
        let a = Self.chapter("Утро", [1, 2]), b = Self.chapter("Полдень", [3, 4]), c = Self.chapter("Вечер", [5, 6])
        let result = Self.compare([a, b, c], [a, c, b])
        #expect(result.chapterMap == [0, 2, 1])
        #expect(result.diff.stats.movedChapters == 1)
        #expect(result.diff.chapters.contains { $0.moved })
        #expect(result.diff.stats.addedChapters == 0 && result.diff.stats.removedChapters == 0)
    }

    @Test("Переименование: тот же текст под новым заголовком — та же глава")
    func renamed() {
        let old = [Self.chapter("Глава 1", [1, 2]), Self.chapter("Глава 2", [3, 4])]
        let new = [Self.chapter("Глава 1", [1, 2]),
                   VersionChapterInput(title: "Встреча", text: ([Self.paragraph(3), Self.paragraph(4)]).joined(separator: "\n"))]
        let result = Self.compare(old, new)
        #expect(result.chapterMap == [0, 1])
        #expect(result.diff.stats.renamedChapters == 1)
        #expect(result.diff.chapters.first?.oldTitle == "Глава 2")
    }

    @Test("Глава переписана целиком, но заголовок тот же — переписана, а не удалена и добавлена")
    func rewrittenChapter() {
        let old = [Self.chapter("Пролог", [1, 2]), Self.chapter("Буря", [3, 4, 5]), Self.chapter("Эпилог", [6, 7])]
        let new = [Self.chapter("Пролог", [1, 2]), Self.chapter("Буря", [30, 40, 50]), Self.chapter("Эпилог", [6, 7])]
        let result = Self.compare(old, new)
        #expect(result.chapterMap == [0, 1, 2])
        let chapter = try? #require(result.diff.chapter(spine: 1))
        #expect(chapter?.kind == .rewritten)
        #expect((chapter?.share ?? 0) > 0.5)
    }

    @Test("Удалённая глава — в сводке, с местом и началом текста")
    func removedChapter() {
        let old = [Self.chapter("Один", [1]), Self.chapter("Два", [2]), Self.chapter("Три", [3])]
        let new = [Self.chapter("Один", [1]), Self.chapter("Три", [3])]
        let result = Self.compare(old, new)
        #expect(result.diff.removed.map(\.title) == ["Два"])
        #expect(result.diff.removed.first?.before == 1)
        #expect(result.diff.removed.first?.preview.hasPrefix("Два") == true)
        #expect(result.diff.headline(russian: true) == "удалено глав: 1")
    }

    // MARK: - Абзацы

    @Test("Шумовые правки не видны, правка пунктуации — «мелкая», по умолчанию скрыта")
    func noiseAndMinor() {
        let original = Self.paragraph(1)
        let noisy = original.replacingOccurrences(of: " ", with: "\u{00A0}").replacingOccurrences(of: "е", with: "ё")
        let punctuated = original.replacingOccurrences(of: ",", with: ";")
        let old = [VersionChapterInput(title: "Глава", text: [original, Self.paragraph(2), Self.paragraph(3)].joined(separator: "\n"))]
        let noise = Self.compare(old, [VersionChapterInput(title: "Глава", text: [noisy, Self.paragraph(2), Self.paragraph(3)].joined(separator: "\n"))])
        #expect(noise.diff.chapters.isEmpty)
        #expect(noise.diff.stats.minorEdits == 0)
        #expect(noise.diff.headline(russian: true) == "текст не изменился")

        let minor = Self.compare(old, [VersionChapterInput(title: "Глава", text: [punctuated, Self.paragraph(2), Self.paragraph(3)].joined(separator: "\n"))])
        #expect(minor.diff.stats.minorEdits == 1)
        #expect(minor.diff.isEmpty)
        #expect(minor.diff.chapters.first?.kind == .minor)
        #expect(minor.diff.headline(russian: true) == "только мелкие правки")
    }

    @Test("Изменённое слово — «изменён» с пословной разметкой; переписанный абзац — «переписан»")
    func modifiedAndRewritten() throws {
        let first = Self.paragraph(1), second = Self.paragraph(2), third = Self.paragraph(3)
        let edited = "Вставка " + first.replacingOccurrences(of: first.split(separator: " ")[3], with: "колокол")
        let rewrittenText = Self.paragraph(77)
        let old = [VersionChapterInput(title: "", text: [first, second, third].joined(separator: "\n"))]
        let newText = [edited, rewrittenText, third].joined(separator: "\n")
        let result = Self.compare(old, [VersionChapterInput(title: "", text: newText)])
        let chapter = try #require(result.diff.chapters.first)
        #expect(chapter.kind == .changed || chapter.kind == .rewritten)
        let modified = try #require(chapter.paragraphs.first { $0.kind == .modified })
        #expect(modified.old == first)
        let inserted = modified.newMarks.map { (newText as NSString).substring(with: NSRange(location: $0.start, length: $0.length)) }
        #expect(inserted.contains("Вставка"))
        #expect(inserted.contains { $0.contains("колокол") })
        let removedWord = String(first.split(separator: " ")[3])
        let removed = modified.oldMarks.map { (first as NSString).substring(with: NSRange(location: $0.start, length: $0.length)) }
        #expect(removed.contains { $0.contains(removedWord.trimmingCharacters(in: .punctuationCharacters)) })
        let rewritten = try #require(chapter.paragraphs.first { $0.kind == .rewritten })
        #expect(rewritten.old == second)
        #expect(result.diff.stats.modifiedParagraphs == 1)
        #expect(result.diff.stats.rewrittenParagraphs == 1)
    }

    @Test("Вставленный и удалённый абзацы: удалённый стоит у следующего уцелевшего")
    func insertedAndDeleted() throws {
        let p = (1...5).map { Self.paragraph($0) }
        let old = [VersionChapterInput(title: "", text: p.joined(separator: "\n"))]
        let newParagraphs = [p[0], Self.paragraph(50, words: 12), p[1], p[3], p[4]]
        let newText = newParagraphs.joined(separator: "\n")
        let result = Self.compare(old, [VersionChapterInput(title: "", text: newText)])
        let chapter = try #require(result.diff.chapters.first)
        let inserted = try #require(chapter.paragraphs.first { $0.kind == .inserted })
        #expect((newText as NSString).substring(with: NSRange(location: inserted.start, length: inserted.length)) == newParagraphs[1])
        let deleted = try #require(chapter.paragraphs.first { $0.kind == .deleted })
        #expect(deleted.old == p[2])
        #expect(deleted.start == (newText as NSString).range(of: p[3]).location)
        #expect(chapter.paragraphs.map(\.start) == chapter.paragraphs.map(\.start).sorted())
    }

    // MARK: - Перенос мест

    @Test("Место и цитата за вставленной главой и абзацем — на своём тексте")
    func mapPoints() throws {
        let old = [Self.chapter("Глава 1", [1, 2]), Self.chapter("Глава 2", [3, 4, 5])]
        let new = [Self.chapter("Глава 1", [1, 2]), Self.chapter("Интерлюдия", [90]),
                   VersionChapterInput(title: "Глава 2", text: ["Глава 2", Self.paragraph(3), Self.paragraph(91), Self.paragraph(4), Self.paragraph(5)].joined(separator: "\n"))]
        let result = Self.compare(old, new)
        let oldText = old[1].text as NSString, newText = new[2].text as NSString
        let place = oldText.range(of: Self.paragraph(4)).location + 25
        let point = try #require(result.map(spine: 1, offset: place))
        #expect(point.spine == 2)
        #expect(point.exact)
        #expect(newText.substring(with: NSRange(location: point.offset, length: 30)) == oldText.substring(with: NSRange(location: place, length: 30)))

        let quoteRange = NSRange(location: oldText.range(of: Self.paragraph(5)).location + 10, length: 40)
        let quote = oldText.substring(with: quoteRange)
        let span = try #require(result.map(spine: 1, start: quoteRange.location, end: NSMaxRange(quoteRange), text: quote))
        #expect(span.status == .moved)
        #expect(newText.substring(with: NSRange(location: span.start, length: span.end - span.start)) == quote)
    }

    @Test("Цитата на неизменном слове в изменённом абзаце — на месте; на переписанных словах — «изменён»")
    func mapInsideModified() throws {
        let original = Self.paragraph(1, words: 30)
        var words = original.split(separator: " ").map(String.init)
        let keptQuote = words[20...23].joined(separator: " ")
        let changedQuote = words[2...4].joined(separator: " ")
        words[3] = "колокол"
        words.insert("вставка", at: 1)
        let edited = words.joined(separator: " ")
        let old = [VersionChapterInput(title: "", text: original)]
        let result = Self.compare(old, [VersionChapterInput(title: "", text: edited)])
        let oldText = original as NSString

        let keptRange = oldText.range(of: keptQuote)
        let kept = try #require(result.map(spine: 0, start: keptRange.location, end: NSMaxRange(keptRange), text: keptQuote))
        #expect(kept.status == .moved)
        #expect((edited as NSString).substring(with: NSRange(location: kept.start, length: kept.end - kept.start)) == keptQuote)

        let changedRange = oldText.range(of: changedQuote)
        let changed = try #require(result.map(spine: 0, start: changedRange.location, end: NSMaxRange(changedRange), text: changedQuote))
        #expect(changed.status == .changed)
        #expect(changed.end > changed.start)
    }

    @Test("Цитата в удалённом абзаце помечается «удалён», в удалённой главе — тоже; место — у следующего абзаца")
    func quoteInDeletedParagraph() throws {
        let p = (1...4).map { Self.paragraph($0) }
        let old = [VersionChapterInput(title: "Один", text: p.joined(separator: "\n")), Self.chapter("Два", [10, 11]),
                   Self.chapter("Три", [12])]
        let newText = [p[0], p[1], p[3]].joined(separator: "\n")
        let new = [VersionChapterInput(title: "Один", text: newText), Self.chapter("Три", [12])]
        let result = Self.compare(old, new)
        let oldText = old[0].text as NSString
        let range = NSRange(location: oldText.range(of: p[2]).location + 5, length: 30)
        let span = try #require(result.map(spine: 0, start: range.location, end: NSMaxRange(range), text: oldText.substring(with: range)))
        #expect(span.status == .removed)
        #expect(span.start == (newText as NSString).range(of: p[3]).location)
        let point = try #require(result.map(spine: 0, offset: range.location))
        #expect(!point.exact)
        #expect(point.offset == (newText as NSString).range(of: p[3]).location)

        let inRemoved = old[1].text as NSString
        let removedQuote = NSRange(location: inRemoved.range(of: Self.paragraph(10)).location, length: 20)
        let lost = try #require(result.map(spine: 1, start: removedQuote.location, end: NSMaxRange(removedQuote), text: inRemoved.substring(with: removedQuote)))
        #expect(lost.status == .removed)
        #expect(lost.spine == 1)
        #expect(lost.start == 0)
    }

    @Test("Сводка: строки по видам изменений, английский тоже")
    func summary() {
        let old = [Self.chapter("Глава 1", [1, 2]), Self.chapter("Глава 2", [3, 4, 5, 6]), Self.chapter("Глава 3", [7])]
        let new = [Self.chapter("Глава 1", [1, 2]),
                   VersionChapterInput(title: "Глава 2", text: ["Глава 2", Self.paragraph(3), Self.paragraph(4), Self.paragraph(5), Self.paragraph(60)].joined(separator: "\n")),
                   Self.chapter("Глава 4", [80, 81])]
        let diff = Self.compare(old, new).diff
        #expect(diff.headline(russian: true).contains("+1 глава"))
        #expect(diff.headline(russian: true).contains("правки в 1 главе"))
        #expect(diff.headline(russian: true).contains("удалено глав: 1"))
        #expect(diff.headline(russian: false).contains("+1 chapter"))
        #expect(diff.details(russian: true).first == "Новые главы: «Глава 4»")
        #expect(diff.details(russian: true).contains { $0.hasPrefix("Удалены: «Глава 3»") })
        #expect(VersionDiff.chaptersLocative(1) == "главе")
        #expect(VersionDiff.chaptersLocative(11) == "главах")
        #expect(VersionDiff.chaptersLocative(21) == "главе")
    }

    @Test("Кэш по паре хешей и сводка книги: чужой хеш не подходит")
    func cache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vdiff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let diff = Self.compare([Self.chapter("Один", [1])], [Self.chapter("Один", [1]), Self.chapter("Два", [2])]).diff
        VersionDiffCache.save(diff, in: directory)
        #expect(VersionDiffCache.load(old: "old", new: "new", in: directory) == diff)
        #expect(VersionDiffCache.load(old: "old", new: "other", in: directory) == nil)
    }
}
