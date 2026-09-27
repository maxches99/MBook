import Foundation
import MBookDomain

/// Встроенные шрифты одной открытой книги: файл из архива (уже без обфускации)
/// регистрируется в `EmbeddedFontStore` при первом упоминании в CSS и снимается,
/// когда документ книги освобождается. Главы разбираются параллельно — под замком.
final class BookFonts: @unchecked Sendable {
    private let load: @Sendable (String) -> Data?
    /// Путь в архиве → ключ в хранилище; nil — файл не шрифт (WOFF, битый, нет в архиве).
    private var keys: [String: String?] = [:]
    private let lock = NSLock()
    private let store: EmbeddedFontStore

    init(store: EmbeddedFontStore = .shared, load: @escaping @Sendable (String) -> Data?) {
        self.store = store
        self.load = load
    }

    deinit {
        for case let key? in keys.values { store.release(key) }
    }

    func key(for path: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = keys[path] { return cached }
        let key = load(path).flatMap { store.add($0) }
        keys[path] = key
        return key
    }

    /// Разрешение списка `font-family` (FORMATS: первое известное семейство):
    /// встроенное в книгу — его начертания; родовое — системный эквивалент в вёрстке;
    /// ничего не подошло — шрифт читателя. Без `fonts` (разбор вне книги) встроенных нет.
    static func family(for names: [String], faces: [StyleSheet.FontFace], fonts: BookFonts?) -> BookFontFamily {
        for name in names {
            switch name {
            case "serif": return .serif
            case "sans-serif": return .sansSerif
            case "monospace": return .monospace
            default: break
            }
            guard let fonts else { continue }
            let embedded = faces.filter { $0.family == name }.compactMap { face in
                fonts.key(for: face.path).map { EmbeddedFontFace(key: $0, bold: face.bold, italic: face.italic) }
            }
            if !embedded.isEmpty { return .embedded(Array(Set(embedded)).sorted { ($0.bold ? 1 : 0, $0.italic ? 1 : 0, $0.key) < ($1.bold ? 1 : 0, $1.italic ? 1 : 0, $1.key) }) }
        }
        return .reader
    }
}
