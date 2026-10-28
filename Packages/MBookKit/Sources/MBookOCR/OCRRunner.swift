import CoreGraphics
import Foundation

/// Как отличить скан от книги с текстом.
public enum ScanDetector {
    /// Страницы для пробы: равномерно по книге, не больше `limit`.
    public static func samplePages(count: Int, limit: Int = 8) -> [Int] {
        guard count > 0 else { return [] }
        guard count > limit else { return Array(0..<count) }
        return (0..<limit).map { $0 * (count - 1) / (limit - 1) }
    }

    /// Скан — если хотя бы у половины пробных страниц нет текстового слоя.
    public static func isScan(_ source: any ScanPageSource) -> Bool {
        let sample = samplePages(count: source.pageCount)
        guard !sample.isEmpty else { return false }
        let bare = sample.filter { !source.hasNativeText(page: $0) }.count
        return bare * 2 >= sample.count
    }

    /// Страницы, которым нужно распознавание: без своего текстового слоя.
    public static func pagesNeedingOCR(_ source: any ScanPageSource) -> [Int] {
        (0..<source.pageCount).filter { !source.hasNativeText(page: $0) }
    }
}

/// Распознавание книги: страницы по одной, в порядке чтения, каждая — сразу на диск.
///
/// Память держится жёстко (ADR-062): страница рисуется, распознаётся и забывается
/// внутри `autoreleasepool` — ни картинка, ни результаты Vision не переживают шаг;
/// в очереди нет ничего, кроме номеров страниц. Перед каждой страницей — проверка
/// `OCRMemoryBudget`. Отмена задачи смотрится между страницами; начатую страницу
/// доводим — она уже почти готова. Уже распознанные страницы пропускаются, поэтому
/// прерванная работа продолжается с того места, где встала.
public struct OCRRunner: Sendable {
    public struct Progress: Sendable, Equatable {
        /// Распознано страниц из тех, которым это нужно.
        public var done: Int
        public var total: Int
    }

    public enum Outcome: Sendable, Equatable {
        /// Все страницы пройдены; `failed` — не нарисовались или не распознались (при следующем запуске — снова).
        case finished(failed: Int)
        /// Задачу отменили: приложение ушло в фон или читатель нажал «Остановить».
        case interrupted
        /// Память не освободилась: продолжим, когда система отпустит.
        case lowMemory
    }

    public let recognizer: any PageRecognizer
    public let store: OCRPageStore
    public var budget: OCRMemoryBudget
    /// Сколько ждать освобождения памяти или остывания и сколько раз, прежде чем сдаться.
    public var waitInterval: Duration = .seconds(3)
    public var waitAttempts = 5

    public init(recognizer: any PageRecognizer = VisionPageRecognizer(), store: OCRPageStore = .shared,
                budget: OCRMemoryBudget = OCRMemoryBudget()) {
        self.recognizer = recognizer
        self.store = store
        self.budget = budget
    }

    /// `only` — распознать только эти страницы (оглавление скана, ADR-113: начало и конец
    /// книги, где обычно «Содержание», и страницы для проверки пунктов); ход — по ним.
    public func run(
        source: any ScanPageSource, hash: String, languages: [String], only: Set<Int>? = nil,
        progress: @Sendable (Progress) -> Void = { _ in }
    ) async -> Outcome {
        let all = ScanDetector.pagesNeedingOCR(source)
        try? store.writeMeta(.init(pagesNeeded: all.count, pageCount: source.pageCount, languages: languages), hash: hash)
        let needed = only.map { subset in all.filter { subset.contains($0) } } ?? all
        let finished = store.donePages(hash: hash)
        var done = needed.filter { finished.contains($0) }.count
        progress(Progress(done: done, total: needed.count))
        var failed = 0

        for page in needed where !finished.contains(page) {
            if Task.isCancelled { return .interrupted }
            guard let side = await waitForRoom() else { return Task.isCancelled ? .interrupted : .lowMemory }

            var result = Self.recognize(source: source, page: page, maxSide: side, recognizer: recognizer, languages: languages)
            if result == nil, side > budget.reducedSide {
                // Не хватило на полный размер — ещё раз, мельче.
                result = Self.recognize(source: source, page: page, maxSide: budget.reducedSide, recognizer: recognizer, languages: languages)
            }
            if let result {
                // Не записалась — как не распознавшаяся: в следующий раз попробуем снова.
                if (try? store.write(result, hash: hash, index: page)) != nil { done += 1 } else { failed += 1 }
            } else {
                failed += 1
            }
            progress(Progress(done: done, total: needed.count))
            await Task.yield()
        }
        return .finished(failed: failed)
    }

    /// Ждёт, пока бюджет даст место; nil — не дождались или задачу отменили.
    private func waitForRoom() async -> Int? {
        for attempt in 0...waitAttempts {
            switch budget.decide() {
            case .full(let side), .reduced(let side):
                return side
            case .wait:
                if attempt == waitAttempts || Task.isCancelled { return nil }
                try? await Task.sleep(for: waitInterval)
            }
        }
        return nil
    }

    /// Одна страница целиком внутри пула: картинка не выходит за его пределы.
    static func recognize(
        source: any ScanPageSource, page: Int, maxSide: Int, recognizer: any PageRecognizer, languages: [String]
    ) -> OCRPage? {
        autoreleasepool {
            guard let image = source.renderPage(page, maxSide: maxSide) else { return nil }
            let aspect = Double(image.width) / Double(max(image.height, 1))
            guard let lines = try? recognizer.recognize(image, languages: languages) else { return nil }
            return OCRTextAssembler.assemble(lines, aspect: aspect, languages: languages)
        }
    }
}
