import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Замер сравнения версий (ADR-111):
///
///     mbook-dump --version-diff старая.fb2 [новая.epub] [--runs N]
///
/// Без второго файла новая версия собирается из старой: глава вставлена в середину,
/// каждый 40-й абзац с правкой слова, каждый 60-й — с правкой пунктуации, каждый
/// 300-й переписан, каждый 500-й удалён, у десятой части абзацев — шум (неразрывные
/// пробелы, другие кавычки и тире, «ё»), две главы переставлены, последняя удалена.
enum VersionDiffBench {
    static func run(_ arguments: [String]) async throws {
        var files: [String] = []
        var runs = 5
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            if argument == "--runs" { runs = rest.popFirst().flatMap(Int.init) ?? runs } else { files.append(argument) }
        }
        guard let oldPath = files.first else {
            print("mbook-dump --version-diff старая [новая] [--runs N]")
            exit(2)
        }
        let (oldInput, oldMs) = try await inputs(oldPath)
        let characters = oldInput.reduce(0) { $0 + ($1.text as NSString).length }
        print(String(format: "Прежняя: %d глав, %d знаков; текст глав (вёрстка без переносов) — %.0f мс", oldInput.count, characters, oldMs))
        let newInput: [VersionChapterInput]
        if files.count > 1 {
            let (input, ms) = try await inputs(files[1])
            newInput = input
            print(String(format: "Новая: %d глав; текст глав — %.0f мс", input.count, ms))
        } else {
            newInput = synthesize(oldInput)
            print("Новая — собрана из прежней: \(newInput.count) глав")
        }

        var times: [Double] = []
        var comparison: VersionComparison?
        for _ in 0..<max(runs, 1) {
            let start = Date()
            comparison = VersionComparer.compare(old: oldInput, new: newInput, oldHash: "a", newHash: "b")
            times.append(Date().timeIntervalSince(start) * 1000)
        }
        guard let comparison else { return }
        let sorted = times.sorted()
        print(String(format: "Сравнение: медиана %.0f мс, лучшее %.0f, худшее %.0f (%d прогонов)",
                     sorted[sorted.count / 2], sorted.first ?? 0, sorted.last ?? 0, times.count))

        // Перенос мест: тысяча точек и цитат по всей книге.
        var mapped = 0, exact = 0
        let start = Date()
        for index in 0..<1000 {
            let spine = index % oldInput.count
            let length = (oldInput[spine].text as NSString).length
            guard length > 60 else { continue }
            let offset = (index * 7919) % (length - 50)
            if let point = comparison.map(spine: spine, offset: offset) {
                mapped += 1
                if point.exact { exact += 1 }
            }
            let text = (oldInput[spine].text as NSString).substring(with: NSRange(location: offset, length: 40))
            _ = comparison.map(spine: spine, start: offset, end: offset + 40, text: text)
        }
        print(String(format: "Перенос 1000 мест и 1000 цитат: %.0f мс; точно на своём слове — %d из %d",
                     Date().timeIntervalSince(start) * 1000, exact, mapped))

        let encoded = try JSONEncoder().encode(comparison.diff)
        print(String(format: "Сводка на диске: %.1f КБ", Double(encoded.count) / 1024))
        print("Итог: \(comparison.diff.headline(russian: true))")
        for line in comparison.diff.details(russian: true) { print("  \(line)") }
    }

    static func inputs(_ path: String) async throws -> ([VersionChapterInput], Double) {
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        let document = try await BookOpener.open(data: data, format: try BookFormatDetector.detect(url: url, data: data)).0
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var titles: [Int: String] = [:]
        func walk(_ entries: [TOCEntry]) {
            for entry in entries {
                if titles[entry.spineIndex] == nil { titles[entry.spineIndex] = entry.title }
                walk(entry.children)
            }
        }
        walk(document.toc)
        let start = Date()
        var result: [VersionChapterInput] = []
        for item in document.spine {
            result.append(VersionChapterInput(title: titles[item.index] ?? "", text: await search.chapterText(at: item.index)))
        }
        return (result, Date().timeIntervalSince(start) * 1000)
    }

    static func synthesize(_ old: [VersionChapterInput]) -> [VersionChapterInput] {
        var counter = 0
        var chapters = old.map { chapter -> VersionChapterInput in
            var paragraphs = chapter.text.components(separatedBy: "\n")
            var output: [String] = []
            for paragraph in paragraphs where !paragraph.isEmpty {
                counter += 1
                var text = paragraph
                if counter % 500 == 0 { continue }
                if counter % 300 == 0 {
                    text = "Этот абзац автор переписал заново: теперь здесь совсем другие слова и другой смысл."
                } else if counter % 40 == 0, let range = text.range(of: " ", options: .backwards) {
                    text.replaceSubrange(range, with: " совершенно ")
                } else if counter % 60 == 0 {
                    text = text.replacingOccurrences(of: ",", with: ";")
                } else if counter % 10 == 0 {
                    text = text.replacingOccurrences(of: " ", with: "\u{00A0}").replacingOccurrences(of: "«", with: "„")
                        .replacingOccurrences(of: "»", with: "“").replacingOccurrences(of: "—", with: "–")
                        .replacingOccurrences(of: "е", with: "ё")
                }
                output.append(text)
            }
            paragraphs = output
            return VersionChapterInput(title: chapter.title, text: paragraphs.joined(separator: "\n"))
        }
        if chapters.count > 4 {
            chapters.swapAt(2, 3)
            chapters.removeLast()
            let inserted = VersionChapterInput(title: "Вставная глава", text: (0..<40).map { number in
                "Новый абзац номер \(number): автор дописал главу посреди книги, и её раньше не было вовсе."
            }.joined(separator: "\n"))
            chapters.insert(inserted, at: chapters.count / 2)
        }
        return chapters
    }
}
