import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// `mbook-dump --typography книга [--chapters N] [--from K] [--repeat R] [--width W] [--size K] [--font F] [--no-hanging]`
/// — обычная и типографская вёрстка (ADR-105) на одних и тех же главах: переносы, лесенки,
/// разброс пробелов, разреженные строки, реки и время вёрстки. Колонка и кегль по
/// умолчанию — как в `--bench` (iPhone 17).
enum TypographyCompare {
    static func run(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: mbook-dump --typography книга [--chapters N] [--from K] [--repeat R] [--width W] [--size K] [--font F] [--no-hanging]")
            exit(2)
        }
        var limit = Int.max
        var from = 0
        var repeats = 1
        var width = Bench.column.width
        var height = Bench.column.height
        var base = ReaderSettings()
        base.hyphenation = true
        var rest = arguments.dropFirst(2)
        while let argument = rest.popFirst() {
            switch argument {
            case "--from": from = rest.popFirst().flatMap(Int.init) ?? from
            case "--repeat": repeats = rest.popFirst().flatMap(Int.init) ?? repeats
            case "--chapters": limit = rest.popFirst().flatMap(Int.init) ?? limit
            case "--width": width = rest.popFirst().flatMap(Double.init).map { CGFloat($0) } ?? width
            case "--height": height = rest.popFirst().flatMap(Double.init).map { CGFloat($0) } ?? height
            case "--size": base.fontSize = rest.popFirst().flatMap(Double.init) ?? base.fontSize
            case "--font": base.fontFamily = rest.popFirst() ?? base.fontFamily
            case "--no-hanging": base.hangingPunctuation = false
            default: break
            }
        }
        let url = URL(fileURLWithPath: arguments[1])
        let data = try Data(contentsOf: url)
        let format = try BookFormatDetector.detect(url: url, data: data)
        let document = try await BookOpener.open(data: data, format: format).0
        let column = CGSize(width: width, height: height)
        let items = Array(document.spine.dropFirst(from).prefix(limit))
        print("«\(document.metadata.title)»: глав \(items.count) из \(document.spine.count), колонка "
              + "\(Int(width))×\(Int(height)), \(base.fontFamily) \(Int(base.fontSize)), висячая пунктуация "
              + (base.hangingPunctuation ? "да" : "нет"))

        var results: [(Typesetting, TypographyMetrics, Double, Double, Int)] = []
        for mode in Typesetting.allCases {
            var settings = base
            settings.typesetting = mode
            var total = TypographyMetrics()
            var times: [Double] = []
            var pages = 0
            for item in Array(repeating: items, count: repeats).flatMap({ $0 }) {
                let node = try await document.content(of: item)
                let clock = Bench.Clock()
                let chapter = AttributedBuilder(settings: settings).build(.init(
                    node: node, spineIndex: item.index, columnWidth: column.width, columnHeight: column.height,
                    bookLanguage: document.metadata.language
                ))
                let boxes = Paginator().paginate(chapter, columnSize: column)
                times.append(clock.elapsed.cpu)
                pages += boxes.count
                let measured = TypographyMetrics.measure(chapter: chapter, pages: boxes, columnSize: column)
                if measured.mismatches > 0 { print("  глава \(item.index): разрывов не по плану \(measured.mismatches)") }
                total.add(measured)
            }
            results.append((mode, total, Bench.percentile(times, 0.5), Bench.percentile(times, 0.95), pages))
        }

        print(Bench.pad("", 30) + results.map { Bench.pad($0.0.title, 40) }.joined())
        let rows = results.map { $0.1.summary() }
        for (index, row) in rows[0].enumerated() {
            print(Bench.pad(row.0, 30) + rows.map { Bench.pad($0[index].1, 40) }.joined())
        }
        print(Bench.pad("страниц", 30) + results.map { Bench.pad("\($0.4)", 40) }.joined())
        print(Bench.pad("вёрстка главы, медиана / p95", 30)
              + results.map { Bench.pad(String(format: "%.1f / %.1f мс ЦП", $0.2, $0.3), 40) }.joined())
    }
}
