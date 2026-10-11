import CoreGraphics
import Foundation
import MBookTypeset
import Observation

/// Что сессия «Читать вместе» (ADR-100) рисует поверх страницы и что читалка может
/// попросить у неё. Живёт в модели читалки, заполняется центром сессии (MBookSharedUI):
/// читалка iOS и Mac не знает про SharePlay, только про эти отметки.
@MainActor
@Observable
public final class ReadTogetherOverlay {
    public struct Mark: Hashable, Sendable, Identifiable {
        public enum Kind: Hashable, Sendable {
            /// Общее выделение в цвете автора.
            case shared
            /// Читаемое вслух предложение или «я здесь».
            case pointer
            /// Строка, с которой начинается страница ведущего.
            case leaderLine
        }

        public let id: UUID
        public let kind: Kind
        public let spineIndex: Int
        /// Смещения в тексте главы без переносов.
        public let start: Int
        public let end: Int
        public let colorIndex: Int
        /// Своё выделение — его можно убрать; чужое — сохранить себе.
        public let isMine: Bool
        public let author: String?
        public let text: String

        public init(id: UUID = UUID(), kind: Kind, spineIndex: Int, start: Int, end: Int, colorIndex: Int,
                    isMine: Bool, author: String? = nil, text: String = "") {
            self.id = id
            self.kind = kind
            self.spineIndex = spineIndex
            self.start = start
            self.end = end
            self.colorIndex = colorIndex
            self.isMine = isMine
            self.author = author
            self.text = text
        }
    }

    /// Сессия идёт, и это её книга.
    public var isActive = false
    public var marks: [Mark] = []
    /// Тап по фразе отмечает её у всех («я здесь») — для чтения вслух своим голосом.
    public var isPointing = false
    public weak var actions: (any ReadTogetherActions)?

    public init() {}

    /// Цвета участников: не похожи на заливки своих цитат и на фиолетовое
    /// подчёркивание присланных слоёв (ADR-063).
    public static func color(_ index: Int, dark: Bool, alpha: CGFloat) -> CGColor {
        let palette: [(CGFloat, CGFloat, CGFloat)] = dark
            ? [(1.0, 0.62, 0.3), (0.3, 0.85, 0.85), (0.95, 0.5, 0.85), (0.6, 0.85, 0.35), (0.55, 0.7, 1.0), (1.0, 0.45, 0.45)]
            : [(0.95, 0.5, 0.1), (0.0, 0.62, 0.65), (0.8, 0.2, 0.65), (0.35, 0.65, 0.1), (0.2, 0.45, 0.9), (0.85, 0.2, 0.2)]
        let rgb = palette[((index % palette.count) + palette.count) % palette.count]
        return CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha)
    }
}

/// Действия сессии, которые просит читалка: из меню выделения и тапом по фразе.
@MainActor
public protocol ReadTogetherActions: AnyObject {
    /// «Показать всем»: выделение видно всем участникам.
    func share(spineIndex: Int, start: Int, end: Int, text: String)
    /// «Я здесь»: фраза подсвечивается у всех.
    func point(spineIndex: Int, start: Int, end: Int)
    /// Убрать своё общее выделение.
    func unshare(_ id: UUID)
}
