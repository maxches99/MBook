import Foundation
import MBookDomain
import MBookTypeset

/// Как место ведущего становится страницей у ведомого (ADR-100). Номер страницы не
/// передаётся вовсе: у участников разные экраны, шрифты и поля, и «страница 12» у
/// одного — середина тринадцатой у другого. Передаётся `ReadingLocator` начала страницы
/// ведущего, а у ведомого показывается его собственная страница, на которой это место
/// стоит, и тонкой полосой — строка, с которой начинается страница ведущего.
public enum ReadTogetherPaging {
    /// Где на страницах ведомого стоит место ведущего.
    public struct Placement: Hashable, Sendable {
        /// Страница, на которой место.
        public let pageIndex: Int
        /// Первая страница экрана (у разворота — левая).
        public let spreadStart: Int
        /// Позиция в строке вёрстки: по ней рисуется полоса строки.
        public let markIndex: Int
    }

    /// Страница с местом `plainOffset` главы. В вёрстке поверх оригинала бывает
    /// вставленный перевод (ADR-050) и мягкие переносы — смещение переводится в
    /// позицию строки вёрстки самой главой.
    public static func placement(plainOffset: Int, in typeset: TypesetChapter, pages: [PageBox], columns: Int) -> Placement? {
        guard !pages.isEmpty else { return nil }
        let clamped = min(max(plainOffset, 0), typeset.plainLength)
        let index = typeset.index(forPlainOffset: clamped)
        let page = max(0, Paginator.pageIndex(for: index, in: pages))
        let columns = max(columns, 1)
        return Placement(pageIndex: page, spreadStart: page - page % columns, markIndex: index)
    }

    /// Что видно у ведомого: глава, знаки от и до (без переносов), доля книги в начале
    /// и в конце экрана.
    public struct Screen: Hashable, Sendable {
        public var spineIndex: Int
        public var start: Int
        public var end: Int
        public var startProgression: Double
        public var endProgression: Double

        public init(spineIndex: Int, start: Int, end: Int, startProgression: Double, endProgression: Double) {
            self.spineIndex = spineIndex
            self.start = start
            self.end = end
            self.startProgression = startProgression
            self.endProgression = endProgression
        }

        public func contains(spineIndex: Int, offset: Int) -> Bool {
            spineIndex == self.spineIndex && offset >= start && offset < max(end, start + 1)
        }
    }

    /// Шаг ведомого, когда пришло место ведущего.
    public enum Step: Hashable, Sendable {
        /// Место уже на экране — не листать: иначе страница дёргалась бы на каждый
        /// чужой разворот, у которого начало чуть другое.
        case stay
        /// К этому знаку главы — тот же файл.
        case reveal(spineIndex: Int, offset: Int)
        /// К этой доле книги — другая редакция: смещения не совпадают.
        case progression(Double)
    }

    public static func step(for place: ReadTogetherPlace, mine: ReadTogetherAvailability, screen: Screen?) -> Step {
        switch mine {
        case .missing:
            return .stay
        case .same where place.exact:
            let target = place.locator
            if let screen, screen.contains(spineIndex: target.spineIndex, offset: target.characterOffset) { return .stay }
            return .reveal(spineIndex: target.spineIndex, offset: target.characterOffset)
        case .same, .similar:
            let value = min(max(place.locator.progression, 0), 1)
            if let screen, value >= screen.startProgression, value < max(screen.endProgression, screen.startProgression + 0.0001) {
                return .stay
            }
            return .progression(value)
        }
    }

    /// Рисовать ли полосу строки ведущего: только когда смещениям можно верить — у
    /// обоих тот же файл. У другой редакции место приблизительное, и полоса на
    /// случайной строке сбивала бы с толку.
    public static func showsMark(for place: ReadTogetherPlace, mine: ReadTogetherAvailability) -> Bool {
        place.exact && mine == .same
    }
}
