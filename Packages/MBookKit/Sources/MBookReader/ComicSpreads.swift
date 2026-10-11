import CoreGraphics
import Foundation

/// Место на экране комикса (ADR-076): страница целиком или половина склеенного
/// разворота. Половины — части картинки: левая и правая, независимо от направления.
public struct ComicSlot: Hashable, Sendable {
    public enum Half: String, Hashable, Sendable { case left, right }

    public var page: Int
    public var half: Half?

    public init(page: Int, half: Half? = nil) {
        self.page = page
        self.half = half
    }

    /// Что показывать от картинки (доли): обрезка полей, у половины — её половина.
    /// Разворот делится пополам уже после обрезки — по середине того, что осталось.
    public func sourceRect(crop: CGRect?) -> CGRect {
        let base = crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        switch half {
        case nil: return base
        case .left: return CGRect(x: base.minX, y: base.minY, width: base.width / 2, height: base.height)
        case .right: return CGRect(x: base.midX, y: base.minY, width: base.width / 2, height: base.height)
        }
    }
}

/// Раскладка страниц комикса по экранам: развороты на широком экране, половины
/// склеенного разворота на узком (ADR-076, продолжает `PageSpreads` из ADR-042).
public enum ComicSpreads {
    public struct Options: Equatable, Sendable {
        /// Две страницы на экран (iPad и окно Mac на боку).
        public var spread = false
        /// Склеенный разворот — половинами (iPhone в портрете). Только без `spread`.
        public var splitWide = false
        /// Обложка одна, пары — со второй страницы.
        public var coverAlone = true
        /// Сдвинуть пары на страницу: в скане потерялась или лишняя страница, и левая
        /// половина рисунка оказалась справа.
        public var shift = false
        /// Манга: первой показывается правая половина разворота.
        public var rightToLeft = false

        public init(spread: Bool = false, splitWide: Bool = false, coverAlone: Bool = true, shift: Bool = false,
                    rightToLeft: Bool = false) {
            self.spread = spread
            self.splitWide = splitWide
            self.coverAlone = coverAlone
            self.shift = shift
            self.rightToLeft = rightToLeft
        }
    }

    /// Экраны по порядку чтения. В развороте страницы — по порядку книги; на экране их
    /// расставляет просмотрщик (у манги первая — правая).
    public static func screens(sizes: [CGSize?], options: Options) -> [[ComicSlot]] {
        if options.spread {
            let leading = (options.coverAlone ? 1 : 0) + (options.shift ? 1 : 0)
            return PageSpreads.screens(sizes: sizes, spread: true, leadingSingles: leading)
                .map { $0.map { ComicSlot(page: $0) } }
        }
        var screens: [[ComicSlot]] = []
        for (page, size) in sizes.enumerated() {
            if options.splitWide, PageSpreads.isWide(size) {
                let halves: [ComicSlot.Half] = options.rightToLeft ? [.right, .left] : [.left, .right]
                for half in halves { screens.append([ComicSlot(page: page, half: half)]) }
            } else {
                screens.append([ComicSlot(page: page)])
            }
        }
        return screens
    }

    /// Номер экрана со страницей; у разделённого разворота — с нужной половиной
    /// (без половины — с первой по порядку чтения).
    public static func screen(containing page: Int, half: ComicSlot.Half? = nil, in screens: [[ComicSlot]]) -> Int {
        if let half, let index = screens.firstIndex(where: { $0.contains(ComicSlot(page: page, half: half)) }) { return index }
        return screens.firstIndex { $0.contains { $0.page == page } } ?? max(0, min(page, screens.count - 1))
    }

    /// Разворот делится пополам на узком экране в портрете (iPhone); на iPad и Mac
    /// страница помещается целиком и так.
    public static func wantsSplit(in size: CGSize) -> Bool {
        size.height > size.width && size.width < 600
    }
}
