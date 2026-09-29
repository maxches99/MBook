import CoreGraphics
import Foundation
import ImageIO
import MBookDomain

/// Обложки полки: уменьшенные копии в кэше с потолком по стоимости (ADR-068).
///
/// Раньше полка при каждом обновлении читала обложки всех книг и держала их целиком,
/// в оригинальном размере: у полки на три тысячи книг это сотни мегабайт и минуты на
/// разбор. Теперь обложка читается, когда ячейка попала на экран, раскодируется сразу
/// в размер ячейки (ImageIO, без полной картинки в памяти) и лежит в `NSCache`: система
/// выбрасывает из него сама, а `removeAll()` зовётся при предупреждении о памяти и уходе
/// в фон.
public final class CoverCache: @unchecked Sendable {
    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// Длинная сторона уменьшенной обложки, пикселей: ячейка полки 190 pt при @3x.
    public static let shelfPixels = 640

    private let cache = NSCache<NSUUID, Entry>()
    private let maxPixel: Int
    private var pressure: MemoryPressure.Token?

    public init(costLimit: Int = 48 << 20, countLimit: Int = 300, maxPixel: Int = CoverCache.shelfPixels) {
        cache.totalCostLimit = costLimit
        cache.countLimit = countLimit
        self.maxPixel = maxPixel
        // Предупреждение о памяти и уход в фон — кэш пустеет; видимые ячейки держат свои.
        pressure = MemoryPressure.shared.observe { [weak self] _ in self?.removeAll() }
    }

    /// Обложка, если она уже в кэше, — без чтения с диска, поэтому годится для `body`.
    public func cached(_ id: UUID) -> CGImage? {
        cache.object(forKey: id as NSUUID)?.image
    }

    /// Обложка книги: из кэша или с диска. Чтение и раскодирование идут вне главного
    /// потока и прекращаются, если ячейка успела уйти с экрана.
    public nonisolated func image(for record: BookRecord, store: LibraryStore) async -> CGImage? {
        guard record.hasCover else { return nil }
        if let hit = cached(record.id) { return hit }
        if Task.isCancelled { return nil }
        guard let image = Self.thumbnail(at: store.coverURL(for: record), maxPixel: maxPixel) else { return nil }
        if Task.isCancelled { return nil }
        cache.setObject(Entry(image), forKey: record.id as NSUUID, cost: image.bytesPerRow * image.height)
        return image
    }

    public func remove(_ id: UUID) {
        cache.removeObject(forKey: id as NSUUID)
    }

    public func removeAll() {
        cache.removeAllObjects()
    }

    /// Уменьшенная копия по длинной стороне. Раскодирование — сразу, в том же потоке:
    /// иначе оно случится при первой отрисовке, на главном.
    public static func thumbnail(at url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return thumbnail(from: source, maxPixel: maxPixel)
    }

    public static func thumbnail(from data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return thumbnail(from: source, maxPixel: maxPixel)
    }

    private static func thumbnail(from source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
