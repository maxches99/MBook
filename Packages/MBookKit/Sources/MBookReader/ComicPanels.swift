import CoreGraphics
import Foundation
import ImageIO

/// Раскладка кадров страницы комикса — дерево разрезов по межкадровым просветам
/// (рекурсивный XY-cut, ADR-071). Прямоугольники — доли страницы, начало — левый
/// верхний угол картинки.
public indirect enum PanelLayout: Codable, Sendable, Equatable {
    /// Кадр.
    case panel(CGRect)
    /// Ряды, разделённые горизонтальными просветами, — сверху вниз.
    case rows([PanelLayout])
    /// Колонки, разделённые вертикальными просветами, — слева направо на картинке.
    case columns([PanelLayout])

    /// Кадры в порядке чтения: ряды сверху вниз, внутри ряда — слева направо,
    /// у манги — справа налево.
    public func ordered(rightToLeft: Bool) -> [CGRect] {
        switch self {
        case .panel(let rect): [rect]
        case .rows(let children): children.flatMap { $0.ordered(rightToLeft: rightToLeft) }
        case .columns(let children): (rightToLeft ? children.reversed() : children).flatMap { $0.ordered(rightToLeft: rightToLeft) }
        }
    }
}

/// Кадры одной страницы — то, что лежит в кэше.
public struct PagePanels: Codable, Sendable, Equatable {
    /// Размер разобранной (уменьшенной) картинки — нужна пропорция страницы, чтобы
    /// вписать её в экран так же, как показывается сама картинка.
    public var imageSize: CGSize
    /// nil — кадров не нашлось (страница без просветов, наклонные кадры, разворот-картинка):
    /// страница показывается целиком.
    public var layout: PanelLayout?

    public init(imageSize: CGSize, layout: PanelLayout?) {
        self.imageSize = imageSize
        self.layout = layout
    }

    public func panels(rightToLeft: Bool) -> [CGRect] {
        layout?.ordered(rightToLeft: rightToLeft) ?? []
    }
}

/// Картинка в оттенках серого, байт на пиксель, строки сверху вниз.
public struct GrayImage: Sendable {
    public let width: Int
    public let height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height, "размер буфера не совпадает с картинкой")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: UInt8) {
        self.init(width: width, height: height, pixels: Array(repeating: fill, count: width * height))
    }

    public subscript(x: Int, y: Int) -> UInt8 {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    /// Закрасить прямоугольник (в пикселях; выходящее за край обрезается).
    public mutating func fill(x: Int, y: Int, width w: Int, height h: Int, value: UInt8) {
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
        guard x0 < x1, y0 < y1 else { return }
        for row in y0..<y1 {
            let base = row * width
            for column in x0..<x1 { pixels[base + column] = value }
        }
    }
}

/// Поиск кадров на странице комикса по межкадровым просветам.
///
/// Страница уменьшается до `maxSide` по длинной стороне и переводится в серое. Фон —
/// по краям страницы: светлый (белая бумага) или тёмный (чёрные поля манги и
/// вебтунов); если края пёстрые (картинка в обрез), просветов нет — кадров тоже.
/// Дальше рекурсивно: область обрезается по «чернилам» (всё, что заметно отличается
/// от фона), ищутся сплошные полосы фона поперёк неё — сначала горизонтальные (ряды),
/// если их нет — вертикальные (колонки); куски режутся дальше, пока режется.
/// Мелочь (номер страницы, обрывки подписей) отбрасывается. Меньше двух кадров —
/// страница целиком. Наклонные просветы прямой полосой не пересекают область — такие
/// кадры остаются одним куском, без ошибки.
public enum PanelDetector {
    public struct Options: Sendable {
        /// Длинная сторона картинки для разбора, пиксели.
        public var maxSide = 600
        /// Просвет — не меньше этой доли стороны страницы (и не меньше двух пикселей).
        public var minGap = 0.006
        /// Кадр — не меньше этой доли стороны страницы по каждой стороне.
        public var minPanelSide = 0.06
        /// Насколько пиксель может отличаться от фона и всё ещё считаться фоном.
        public var tolerance = 40
        /// Строка или столбец фона могут содержать столько «чернил» (доля длины):
        /// пыль сканера и артефакты JPEG.
        public var noise = 0.004
        /// Доля краёв страницы, которая должна быть фоном, чтобы искать просветы.
        public var uniformBorder = 0.7
        /// Поле вокруг кадра, доля стороны страницы: рамка кадра не обрезается.
        public var padding = 0.006

        public init() {}
    }

    /// Кадры страницы из файла картинки (PNG, JPEG…). nil — картинку не прочитать.
    public static func detect(data: Data, options: Options = Options()) -> PagePanels? {
        autoreleasepool {
            guard let image = gray(from: data, maxSide: options.maxSide) else { return nil }
            return PagePanels(imageSize: CGSize(width: image.width, height: image.height),
                              layout: detect(image, options: options))
        }
    }

    /// Кадры на уже уменьшенной серой картинке. nil — страница целиком.
    public static func detect(_ image: GrayImage, options: Options = Options()) -> PanelLayout? {
        guard image.width >= 16, image.height >= 16, let background = background(of: image, options: options) else { return nil }
        var ink = [Bool](repeating: false, count: image.width * image.height)
        for index in ink.indices {
            ink[index] = abs(Int(image.pixels[index]) - background) > options.tolerance
        }
        let mask = Mask(width: image.width, height: image.height, ink: ink)
        let context = Context(
            mask: mask,
            minGapRows: max(2, Int((Double(image.height) * options.minGap).rounded())),
            minGapColumns: max(2, Int((Double(image.width) * options.minGap).rounded())),
            minWidth: max(4, Int(Double(image.width) * options.minPanelSide)),
            minHeight: max(4, Int(Double(image.height) * options.minPanelSide)),
            noise: options.noise
        )
        guard let tree = cut(Region(x0: 0, y0: 0, x1: image.width, y1: image.height), context: context, depth: 0) else { return nil }
        let pixelRects = tree.ordered(rightToLeft: false)
        guard pixelRects.count >= 2 else { return nil }
        // Один «кадр» на почти всю страницу и мелочь рядом — это не раскадровка.
        let pageArea = Double(image.width * image.height)
        if pixelRects.contains(where: { Double($0.width * $0.height) > pageArea * 0.85 }) { return nil }
        let padX = Double(image.width) * options.padding
        let padY = Double(image.height) * options.padding
        return normalize(tree, width: Double(image.width), height: Double(image.height), padX: padX, padY: padY)
    }

    // MARK: - Фон

    /// Уровень фона по полосе вдоль краёв: медиана, если края достаточно однородны.
    static func background(of image: GrayImage, options: Options) -> Int? {
        let band = max(1, min(image.width, image.height) / 100)
        var histogram = [Int](repeating: 0, count: 256)
        var total = 0
        for y in 0..<image.height {
            let edgeRow = y < band || y >= image.height - band
            for x in 0..<image.width where edgeRow || x < band || x >= image.width - band {
                histogram[Int(image[x, y])] += 1
                total += 1
            }
        }
        guard total > 0 else { return nil }
        var seen = 0
        var median = 0
        for (level, count) in histogram.enumerated() {
            seen += count
            if seen * 2 >= total { median = level; break }
        }
        // Серые края — не фон бумаги и не чёрные поля: скорее картинка в обрез.
        guard median >= 150 || median <= 90 else { return nil }
        let low = max(0, median - options.tolerance), high = min(255, median + options.tolerance)
        let near = histogram[low...high].reduce(0, +)
        guard Double(near) >= Double(total) * options.uniformBorder else { return nil }
        return median
    }

    // MARK: - Разрез

    struct Mask {
        let width: Int
        let height: Int
        let ink: [Bool]
    }

    struct Context {
        let mask: Mask
        let minGapRows: Int
        let minGapColumns: Int
        let minWidth: Int
        let minHeight: Int
        let noise: Double
    }

    struct Region: Equatable {
        var x0, y0, x1, y1: Int
        var width: Int { x1 - x0 }
        var height: Int { y1 - y0 }
        var rect: CGRect { CGRect(x: x0, y: y0, width: width, height: height) }
    }

    /// Сколько «чернил» в каждой строке (по `rows`) или столбце области.
    static func profile(_ region: Region, rows: Bool, mask: Mask) -> [Int] {
        var counts = [Int](repeating: 0, count: rows ? region.height : region.width)
        for y in region.y0..<region.y1 {
            let base = y * mask.width
            for x in region.x0..<region.x1 where mask.ink[base + x] {
                counts[rows ? y - region.y0 : x - region.x0] += 1
            }
        }
        return counts
    }

    /// Куски между просветами: полуинтервалы в координатах профиля.
    static func segments(_ profile: [Int], threshold: Int, minGap: Int) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start: Int?
        var gap = 0
        for (index, count) in profile.enumerated() {
            if count > threshold {
                if let open = start, gap >= minGap {
                    result.append(open..<(index - gap))
                    start = index
                } else if start == nil {
                    start = index
                }
                gap = 0
            } else if start != nil {
                gap += 1
            }
        }
        if let open = start { result.append(open..<(profile.count - gap)) }
        return result
    }

    static func cut(_ region: Region, context: Context, depth: Int) -> PanelLayout? {
        let mask = context.mask
        let rowProfile = profile(region, rows: true, mask: mask)
        let rowThreshold = Int(Double(region.width) * context.noise)
        let rowParts = segments(rowProfile, threshold: rowThreshold, minGap: context.minGapRows)
        guard let firstRow = rowParts.first, let lastRow = rowParts.last else { return nil }
        // Обрезать по чернилам сверху и снизу.
        var trimmed = Region(x0: region.x0, y0: region.y0 + firstRow.lowerBound, x1: region.x1, y1: region.y0 + lastRow.upperBound)
        let columnProfile = profile(trimmed, rows: false, mask: mask)
        let columnThreshold = Int(Double(trimmed.height) * context.noise)
        let columnParts = segments(columnProfile, threshold: columnThreshold, minGap: context.minGapColumns)
        guard let firstColumn = columnParts.first, let lastColumn = columnParts.last else { return nil }
        trimmed.x1 = trimmed.x0 + lastColumn.upperBound
        trimmed.x0 += firstColumn.lowerBound
        guard trimmed.width >= context.minWidth, trimmed.height >= context.minHeight else { return nil }
        guard depth < 12 else { return .panel(trimmed.rect) }

        // Сначала ряды: горизонтальный просвет через всю область — граница рядов.
        if rowParts.count > 1 {
            let children = rowParts.compactMap { part in
                cut(Region(x0: trimmed.x0, y0: region.y0 + part.lowerBound, x1: trimmed.x1, y1: region.y0 + part.upperBound),
                    context: context, depth: depth + 1)
            }
            return combine(children, rows: true, fallback: trimmed)
        }
        if columnParts.count > 1 {
            let children = columnParts.compactMap { part in
                cut(Region(x0: region.x0 + part.lowerBound, y0: trimmed.y0, x1: region.x0 + part.upperBound, y1: trimmed.y1),
                    context: context, depth: depth + 1)
            }
            return combine(children, rows: false, fallback: trimmed)
        }
        return .panel(trimmed.rect)
    }

    private static func combine(_ children: [PanelLayout], rows: Bool, fallback: Region) -> PanelLayout? {
        switch children.count {
        case 0: return nil
        case 1: return children[0]
        default:
            // Вложенные ряды в рядах (колонки в колонках) — один уровень: порядок тот же.
            let flat = children.flatMap { child -> [PanelLayout] in
                switch (child, rows) {
                case (.rows(let inner), true), (.columns(let inner), false): inner
                default: [child]
                }
            }
            return rows ? .rows(flat) : .columns(flat)
        }
    }

    private static func normalize(_ layout: PanelLayout, width: Double, height: Double, padX: Double, padY: Double) -> PanelLayout {
        switch layout {
        case .panel(let rect):
            let padded = rect.insetBy(dx: -padX, dy: -padY).intersection(CGRect(x: 0, y: 0, width: width, height: height))
            return .panel(CGRect(x: padded.minX / width, y: padded.minY / height,
                                 width: padded.width / width, height: padded.height / height))
        case .rows(let children): return .rows(children.map { normalize($0, width: width, height: height, padX: padX, padY: padY) })
        case .columns(let children): return .columns(children.map { normalize($0, width: width, height: height, padX: padX, padY: padY) })
        }
    }

    // MARK: - Картинка

    /// Картинка через ImageIO сразу уменьшенной (полная страница в память не попадает)
    /// и в оттенках серого. Прозрачное — белым.
    static func gray(from data: Data, maxSide: Int) -> GrayImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxSide, 64),
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = thumbnail.width, height = thumbnail.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(thumbnail, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? GrayImage(width: width, height: height, pixels: pixels) : nil
    }
}

// MARK: - Листание по кадрам

/// Место в просмотре по кадрам: страница и кадр на ней; `panel == nil` — страница целиком.
public struct GuidedStep: Equatable, Sendable {
    public var page: Int
    public var panel: Int?

    public init(page: Int, panel: Int? = nil) {
        self.page = page
        self.panel = panel
    }
}

/// Порядок шагов по кадрам. Новая страница сначала показывается целиком, дальше —
/// кадры по одному; после последнего кадра — следующая страница. Назад — зеркально:
/// с целой страницы — на последний кадр предыдущей. Страница без кадров (или кадры
/// ещё не найдены, `panelCount` вернул nil) — один шаг, страница целиком.
public enum GuidedNavigation {
    public static func next(from step: GuidedStep, pageCount: Int, panelCount: (Int) -> Int?) -> GuidedStep? {
        let count = panelCount(step.page) ?? 0
        let nextPanel = (step.panel ?? -1) + 1
        if nextPanel < count { return GuidedStep(page: step.page, panel: nextPanel) }
        return step.page + 1 < pageCount ? GuidedStep(page: step.page + 1) : nil
    }

    public static func previous(from step: GuidedStep, pageCount: Int, panelCount: (Int) -> Int?) -> GuidedStep? {
        if let panel = step.panel {
            return GuidedStep(page: step.page, panel: panel > 0 ? panel - 1 : nil)
        }
        guard step.page > 0 else { return nil }
        let page = min(step.page - 1, pageCount - 1)
        let count = panelCount(page) ?? 0
        return GuidedStep(page: page, panel: count > 0 ? count - 1 : nil)
    }

    /// Увеличение и сдвиг, чтобы кадр встал посередине области просмотра. Страница
    /// размером `imageSize` вписана в `viewport` по центру (как `aspectRatio(.fit)`);
    /// увеличение — вокруг центра области, сдвиг применяется после него
    /// (`scaleEffect` + `offset` в SwiftUI). `panel` — доли страницы.
    public static func focus(on panel: CGRect, imageSize: CGSize, in viewport: CGSize, margin: CGFloat = 0.94,
                             maxZoom: CGFloat = 5) -> (zoom: CGFloat, offset: CGSize) {
        guard imageSize.width > 0, imageSize.height > 0, viewport.width > 0, viewport.height > 0 else { return (1, .zero) }
        let fit = min(viewport.width / imageSize.width, viewport.height / imageSize.height)
        let shown = CGSize(width: imageSize.width * fit, height: imageSize.height * fit)
        let origin = CGPoint(x: (viewport.width - shown.width) / 2, y: (viewport.height - shown.height) / 2)
        let rect = CGRect(x: origin.x + panel.minX * shown.width, y: origin.y + panel.minY * shown.height,
                          width: max(panel.width * shown.width, 1), height: max(panel.height * shown.height, 1))
        let zoom = min(max(min(viewport.width / rect.width, viewport.height / rect.height) * margin, 1), maxZoom)
        let offset = CGSize(width: -(rect.midX - viewport.width / 2) * zoom, height: -(rect.midY - viewport.height / 2) * zoom)
        return (zoom, offset)
    }
}
