import Foundation
import MBookDomain

/// Рукописная заметка Apple Pencil (ADR-054). Привязана к тексту, а не к странице:
/// якорь — кусок главы в тех же смещениях, что у цитат (ADR-014), положение —
/// относительно строки якоря (`InkPlacement`). После смены кегля, полей или
/// поворота заметка встаёт рядом со своим текстом, где бы он ни оказался.
public struct InkNote: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var spineIndex: Int
    /// Якорь — смещения в тексте главы без мягких переносов.
    public var startOffset: Int
    public var endOffset: Int
    /// Текст якоря — подпись в списке заметок и запасной ориентир.
    public var text: String
    public var placement: InkPlacement
    /// Рисунок PencilKit (`PKDrawing.dataRepresentation()`), начало координат —
    /// левый верхний угол рамки рисунка. Модель про PencilKit не знает: рисует
    /// и правит его интерфейс.
    public var drawing: Data
    public let createdAt: Date
    /// Когда дорисовывали или стирали, — для синхронизации: побеждает свежая правка.
    public var modifiedAt: Date?

    public init(
        id: UUID = UUID(),
        spineIndex: Int,
        startOffset: Int,
        endOffset: Int,
        text: String,
        placement: InkPlacement,
        drawing: Data,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.spineIndex = spineIndex
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = text
        self.placement = placement
        self.drawing = drawing
        self.createdAt = createdAt
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: startOffset)
    }

    public var updatedAt: Date { modifiedAt ?? createdAt }
}

extension BookAnnotations {
    /// Новая заметка или правка старой (по id).
    public mutating func upsertInk(_ note: InkNote) {
        if let index = inks.firstIndex(where: { $0.id == note.id }) {
            inks[index] = note
        } else {
            inks.append(note)
        }
    }

    public mutating func removeInks(_ ids: Set<UUID>, at date: Date = Date()) {
        inks.removeAll { ids.contains($0.id) }
        for id in ids { deleted[id] = date }
    }

    /// Порядок чтения: глава, затем место в ней.
    public var sortedInks: [InkNote] {
        inks.sorted { ($0.spineIndex, $0.startOffset, $0.createdAt) < ($1.spineIndex, $1.startOffset, $1.createdAt) }
    }
}

extension HighlightColor {
    /// Цвет цитаты, ближайший к цвету чернил: подчёркивание зелёным маркером
    /// становится зелёной цитатой. Серые и чёрные чернила цвета не выбирают — nil.
    /// `hue` — 0…1, как у `UIColor`/`NSColor`.
    public static func nearest(hue: Double, saturation: Double, brightness: Double) -> HighlightColor? {
        guard saturation >= 0.25, brightness >= 0.25 else { return nil }
        let degrees = (hue.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * 360
        switch degrees {
        case 25..<75: return .yellow
        case 75..<170: return .green
        case 170..<265: return .blue
        default: return .pink
        }
    }
}
