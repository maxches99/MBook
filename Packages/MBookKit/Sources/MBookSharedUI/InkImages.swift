#if canImport(PencilKit)
import CoreGraphics
import Foundation
import MBookLibrary
import PencilKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Картинки рукописных заметок (ADR-054). Рисунок хранится данными PencilKit;
/// растр строится под масштаб и тему и держится, пока заметку не поправили.
/// Чернила PencilKit подстраиваются под тему сами — чёрная ручка на тёмной
/// странице светлая, как в «Заметках».
@MainActor
public final class InkImageCache {
    private struct Key: Hashable {
        let id: UUID
        let updatedAt: Date
        let drawing: Int
        /// Масштаб в сотых: близкие значения дают один растр.
        let scale: Int
        let dark: Bool
    }

    private var images: [Key: CGImage] = [:]

    public init() {}

    public func image(for note: InkNote, scale: CGFloat, dark: Bool) -> CGImage? {
        let key = Key(
            id: note.id, updatedAt: note.updatedAt, drawing: note.drawing.count,
            scale: Int((scale * 100).rounded()), dark: dark
        )
        if let cached = images[key] { return cached }
        guard let image = Self.render(note, scale: scale, dark: dark) else { return nil }
        if images.count > 64 { images.removeAll() }
        images[key] = image
        return image
    }

    /// Растр рисунка: `scale` — пикселей на точку рисунка.
    public static func render(_ note: InkNote, scale: CGFloat, dark: Bool) -> CGImage? {
        guard let drawing = try? PKDrawing(data: note.drawing), !drawing.strokes.isEmpty else { return nil }
        let rect = CGRect(x: 0, y: 0, width: max(note.placement.width, 1), height: max(note.placement.height, 1))
        var result: CGImage?
        #if canImport(UIKit)
        UITraitCollection(userInterfaceStyle: dark ? .dark : .light).performAsCurrent {
            result = drawing.image(from: rect, scale: max(scale, 0.1)).cgImage
        }
        #else
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            result = drawing.image(from: rect, scale: max(scale, 0.1)).cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        #endif
        return result
    }
}

/// Миниатюра заметки для списка заметок книги. Чернила — под тему списка.
public struct InkThumbnail: View {
    let note: InkNote
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    public init(note: InkNote) {
        self.note = note
    }

    public var body: some View {
        let side: CGFloat = 56
        let fit = min(side / max(note.placement.width, 1), side / max(note.placement.height, 1), 1)
        Group {
            if let image = InkImageCache.render(note, scale: fit * displayScale, dark: colorScheme == .dark) {
                Image(decorative: image, scale: displayScale)
            } else {
                Image(systemName: "pencil.tip").foregroundStyle(.secondary)
            }
        }
        .frame(width: side, height: side)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}
#endif
