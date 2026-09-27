import CoreGraphics
import Foundation
import ImageIO

/// Размер страницы из INFO и поворот, с которым её показывать.
public struct DjVuPageInfo: Sendable, Equatable {
    /// Размер в пикселях без учёта поворота.
    public let width: Int
    public let height: Int
    public let dpi: Int
    /// Поворот по часовой стрелке: 0, 90, 180 или 270.
    public let rotation: Int

    /// Размер на экране — с учётом поворота.
    public var displaySize: CGSize {
        rotation % 180 == 0 ? CGSize(width: width, height: height) : CGSize(width: height, height: width)
    }
}

/// Документ DjVu: одностраничный FORM:DJVU или многостраничный «бандл»
/// FORM:DJVM с каталогом DIRM. Файл разбирается только по заголовкам кусков —
/// страницы декодируются по требованию (`render`), текст — тоже.
public final class DjVuDocument: @unchecked Sendable {
    struct Page {
        let id: String
        let title: String?
        let form: IFFChunk
        let info: DjVuPageInfo
    }

    public let data: Data
    private let pages: [Page]
    /// Компоненты бандла по идентификатору — для INCL (общие словари символов).
    private let components: [String: IFFChunk]
    public let outline: [DjVuOutlineItem]

    private let lock = NSLock()
    private var dictionaries: [String: JB2Dictionary] = [:]

    public static func isDjVu(_ data: Data) -> Bool {
        data.prefix(8).elementsEqual(Array("AT&TFORM".utf8))
    }

    public init(data: Data) throws {
        guard Self.isDjVu(data), data.count >= 16 else { throw DjVuError.corrupted("нет сигнатуры AT&TFORM") }
        self.data = data
        var pages: [Page] = []
        var components: [String: IFFChunk] = [:]
        var navm: IFFChunk?
        try data.withUnsafeBytes { bytes in
            guard let root = try IFF.chunks(bytes, from: 4, to: bytes.count, deep: false).first, let type = root.formType else {
                throw DjVuError.corrupted("нет корневого FORM")
            }
            switch type {
            case "DJVU":
                let form = IFFChunk(id: "FORM", range: root.range, formType: type,
                                    children: try IFF.chunks(bytes, from: root.range.lowerBound, to: root.range.upperBound, deep: true))
                pages = [Page(id: "", title: nil, form: form, info: try Self.info(of: form, bytes))]
            case "DJVM":
                let children = try IFF.chunks(bytes, from: root.range.lowerBound, to: root.range.upperBound, deep: false)
                guard let dirm = children.first(where: { $0.id == "DIRM" }) else { throw DjVuError.corrupted("нет каталога DIRM") }
                navm = children.first { $0.id == "NAVM" }
                let forms = children.filter { $0.id == "FORM" }
                let directory = try Self.directory(Array(bytes[dirm.range]))
                // Компонент — по смещению из DIRM (на заголовок FORM), иначе по порядку.
                var byOffset: [Int: IFFChunk] = [:]
                for form in forms { byOffset[form.range.lowerBound - 12] = form }
                for (index, entry) in directory.enumerated() {
                    guard let shallow = byOffset[entry.offset] ?? byOffset[entry.offset + 4]
                            ?? (index < forms.count ? forms[index] : nil) else { continue }
                    let form = IFFChunk(id: "FORM", range: shallow.range, formType: shallow.formType,
                                        children: try IFF.chunks(bytes, from: shallow.range.lowerBound, to: shallow.range.upperBound, deep: true))
                    components[entry.id] = form
                    if entry.isPage, form.formType == "DJVU" {
                        pages.append(Page(id: entry.id, title: entry.title, form: form, info: try Self.info(of: form, bytes)))
                    }
                }
            case "DJVI":
                throw DjVuError.unsupported(String(localized: "это часть документа, а не книга"))
            default:
                throw DjVuError.unsupported("FORM:\(type)")
            }
        }
        guard !pages.isEmpty else { throw DjVuError.corrupted("в документе нет страниц") }
        self.pages = pages
        self.components = components
        if let navm, let bytes = try? BZZ.decode(data.withUnsafeBytes { Array($0[navm.range]) }) {
            outline = DjVuOutline.parse(bytes) { url in Self.resolve(url, pages: pages) }
        } else {
            outline = []
        }
    }

    public var pageCount: Int { pages.count }

    public func info(ofPage index: Int) -> DjVuPageInfo { pages[index].info }

    // MARK: - Каталог и INFO

    struct DirectoryEntry {
        let offset: Int
        let id: String
        let title: String?
        let isPage: Bool
    }

    static func directory(_ bytes: [UInt8]) throws -> [DirectoryEntry] {
        var reader = ByteReader(bytes)
        guard let flags = reader.uint8(), let count = reader.uint16() else { throw DjVuError.corrupted("короткий DIRM") }
        guard flags & 0x80 != 0 else {
            throw DjVuError.unsupported(String(localized: "многофайловый (indirect) DjVu — страницы лежат в отдельных файлах. Соберите книгу в один файл (например, djvmcvt -b)"))
        }
        var offsets: [Int] = []
        for _ in 0..<count {
            guard let offset = reader.uint32() else { throw DjVuError.corrupted("короткий DIRM") }
            offsets.append(offset)
        }
        var meta = ByteReader(try BZZ.decode(bytes[reader.offset...]))
        for _ in 0..<count { _ = meta.uint24() }
        var types: [Int] = []
        for _ in 0..<count { types.append(meta.uint8() ?? 1) }
        var entries: [DirectoryEntry] = []
        for index in 0..<count {
            let id = meta.cString() ?? "\(index)"
            if types[index] & 0x80 != 0 { _ = meta.cString() }
            let title = types[index] & 0x40 != 0 ? meta.cString() : nil
            entries.append(DirectoryEntry(offset: offsets[index], id: id, title: title, isPage: types[index] & 0x3F == 1))
        }
        return entries
    }

    static func info(of form: IFFChunk, _ bytes: UnsafeRawBufferPointer) throws -> DjVuPageInfo {
        guard let chunk = form.child("INFO"), chunk.range.count >= 4 else { throw DjVuError.corrupted("у страницы нет INFO") }
        let raw = Array(bytes[chunk.range])
        let width = Int(raw[0]) << 8 | Int(raw[1])
        let height = Int(raw[2]) << 8 | Int(raw[3])
        // dpi — единственное поле little-endian.
        var dpi = raw.count >= 8 ? Int(raw[6]) | Int(raw[7]) << 8 : 300
        if dpi < 25 || dpi > 6000 { dpi = 300 }
        let rotation: Int
        switch raw.count >= 10 ? raw[9] & 0x07 : 1 {
        case 6: rotation = 270  // 90° против часовой
        case 2: rotation = 180
        case 5: rotation = 90
        default: rotation = 0
        }
        guard width > 0, height > 0 else { throw DjVuError.corrupted("пустая страница") }
        return DjVuPageInfo(width: width, height: height, dpi: dpi, rotation: rotation)
    }

    /// Ссылка оглавления: «#id» компонента, «#название» страницы или «#номер» (с единицы).
    static func resolve(_ url: String, pages: [Page]) -> Int? {
        guard url.hasPrefix("#") else { return nil }
        let target = String(url.dropFirst())
        if let index = pages.firstIndex(where: { $0.id == target }) { return index }
        if let index = pages.firstIndex(where: { $0.title == target }) { return index }
        if let number = Int(target), number >= 1, number <= pages.count { return number - 1 }
        return nil
    }

    // MARK: - Куски

    private func bytes(_ chunk: IFFChunk) -> [UInt8] {
        data.withUnsafeBytes { Array($0[chunk.range]) }
    }

    /// Общий словарь символов по INCL страницы (кэшируется на документ).
    private func dictionary(for form: IFFChunk) throws -> JB2Dictionary? {
        for include in form.children("INCL") {
            let id = String(decoding: bytes(include), as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
            lock.lock()
            let cached = dictionaries[id]
            lock.unlock()
            if let cached { return cached }
            guard let component = components[id], let djbz = component.child("Djbz") else { continue }
            let dictionary = try JB2Dictionary.decode(bytes(djbz)) { try self.dictionary(for: component) }
            lock.lock()
            dictionaries[id] = dictionary
            lock.unlock()
            return dictionary
        }
        return nil
    }

    /// Есть ли у страницы текстовый слой — без распаковки.
    public func hasText(page index: Int) -> Bool {
        pages[index].form.child("TXTz") != nil || pages[index].form.child("TXTa") != nil
    }

    /// Скрытый текст страницы или nil, если слоя нет.
    public func text(ofPage index: Int) -> DjVuPageText? {
        let page = pages[index]
        let raw: [UInt8]
        if let chunk = page.form.child("TXTz") {
            guard let decoded = try? BZZ.decode(bytes(chunk)) else { return nil }
            raw = decoded
        } else if let chunk = page.form.child("TXTa") {
            raw = bytes(chunk)
        } else {
            return nil
        }
        return DjVuPageText.parse(raw, pageWidth: page.info.width, pageHeight: page.info.height)
    }

    // MARK: - Страница картинкой

    /// Страница картинкой шириной не меньше `width` точек (на экране, с
    /// поворотом): маска JB2 и фон IW44 декодируются сразу в уменьшенном
    /// масштабе — целое уменьшение, чтобы не рисовать лишнее.
    public func render(page index: Int, width: Int) throws -> CGImage {
        let page = pages[index]
        let info = page.info
        let display = Int(info.displaySize.width)
        let reduction = max(1, min(display / max(width, 1), 64))
        let composed = try compose(page, reduction: reduction)
        return rotate(composed, by: info.rotation)
    }

    /// Обложка — первая страница, JPEG не больше `side` точек по длинной стороне.
    public func coverJPEG(side: Int = 600) -> Data? {
        let size = pages[0].info.displaySize
        let longest = max(size.width, size.height)
        let width = max(1, Int(CGFloat(side) * size.width / max(longest, 1)))
        guard let image = try? render(page: 0, width: width) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private func compose(_ page: Page, reduction r: Int) throws -> CGImage {
        let width = page.info.width
        let height = page.info.height
        let outWidth = (width + r - 1) / r
        let outHeight = (height + r - 1) / r
        let form = page.form

        // Маска: сколько чёрных пикселей попало в каждую точку результата и
        // номер символа, закрасившего её последним (для палитры FGbz).
        var coverage = [UInt16](repeating: 0, count: outWidth * outHeight)
        var blitIndex: [Int32] = []
        var palette: Palette?
        let sjbz = form.child("Sjbz")
        if let sjbz {
            let mask = try JB2Image.decode(bytes(sjbz)) { try self.dictionary(for: form) }
            palette = form.child("FGbz").flatMap { Palette(self.bytes($0)) }
            if palette?.indices.isEmpty == false { blitIndex = [Int32](repeating: -1, count: outWidth * outHeight) }
            rasterize(mask, pageWidth: width, pageHeight: height, reduction: r, outWidth: outWidth,
                      coverage: &coverage, blitIndex: &blitIndex)
        }
        return try finish(page, mask: sjbz != nil, coverage: coverage, blitIndex: blitIndex, palette: palette,
                          reduction: r, outWidth: outWidth, outHeight: outHeight)
    }

    private func rasterize(_ mask: JB2Image, pageWidth: Int, pageHeight: Int, reduction r: Int, outWidth: Int,
                           coverage: inout [UInt16], blitIndex: inout [Int32]) {
        let tracksBlits = !blitIndex.isEmpty
        coverage.withUnsafeMutableBufferPointer { cov in
            blitIndex.withUnsafeMutableBufferPointer { owners in
                // Маска JB2 может отличаться размером от INFO: ставим её от левого нижнего угла.
                let offsetY = pageHeight - mask.height
                for (number, blit) in mask.blits.enumerated() {
                    let shape = blit.shape
                    guard shape.width > 0, shape.height > 0 else { continue }
                    let top = mask.height - blit.bottom - shape.height + offsetY
                    let firstColumn = max(0, -blit.left)
                    let lastColumn = min(shape.width, pageWidth - blit.left)
                    guard firstColumn < lastColumn else { continue }
                    shape.pixels.withUnsafeBufferPointer { pixels in
                        for row in 0..<shape.height {
                            let y = top + row
                            guard y >= 0, y < pageHeight else { continue }
                            let outRow = (y / r) * outWidth
                            let source = pixels.baseAddress! + row * shape.width
                            var x = blit.left + firstColumn
                            var outX = x / r
                            var phase = x - outX * r
                            for column in firstColumn..<lastColumn {
                                if source[column] != 0 {
                                    cov[outRow + outX] &+= 1
                                    if tracksBlits { owners[outRow + outX] = Int32(number) }
                                }
                                x += 1
                                phase += 1
                                if phase == r {
                                    phase = 0
                                    outX += 1
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func finish(_ page: Page, mask hasMask: Bool, coverage: [UInt16], blitIndex: [Int32], palette: Palette?,
                        reduction r: Int, outWidth: Int, outHeight: Int) throws -> CGImage {
        let width = page.info.width
        let height = page.info.height
        let form = page.form
        let background = try raster(form, iw44: "BG44", jpeg: "BGjp", pageWidth: width, pageHeight: height, reduction: r)
        let foreground = hasMask ? try raster(form, iw44: "FG44", jpeg: "FGjp", pageWidth: width, pageHeight: height, reduction: r) : nil
        let colors = palette?.colors ?? []

        // Чистый чёрно-белый скан — серая картинка вчетверо легче цветной.
        if background == nil, foreground == nil, colors.allSatisfy({ $0 == (0, 0, 0) }) {
            var gray = [UInt8](repeating: 255, count: outWidth * outHeight)
            for oy in 0..<outHeight {
                let area = Self.area(oy, r, height)
                for ox in 0..<outWidth {
                    let count = Int(coverage[oy * outWidth + ox])
                    guard count > 0 else { continue }
                    let full = area * Self.area(ox, r, width)
                    gray[oy * outWidth + ox] = UInt8(255 - 255 * min(count, full) / full)
                }
            }
            return try Self.image(gray, width: outWidth, height: outHeight, components: 1)
        }

        var rgb = [UInt8](repeating: 255, count: outWidth * outHeight * 4)
        // Где в слоях лежит центр каждой точки результата — заранее, по осям.
        let centersX = (0..<outWidth).map { min($0 * r + r / 2, width - 1) }
        let backgroundColumns = background.map { layer in centersX.map { layer.column(x: $0) } } ?? []
        let foregroundColumns = foreground.map { layer in centersX.map { layer.column(x: $0) } } ?? []
        for oy in 0..<outHeight {
            let areaY = Self.area(oy, r, height)
            let centerY = min(oy * r + r / 2, height - 1)
            let backgroundRow = background?.rowStart(y: centerY) ?? 0
            let foregroundRow = foreground?.rowStart(y: centerY) ?? 0
            for ox in 0..<outWidth {
                var color = background?.color(backgroundRow + backgroundColumns[ox]) ?? (255, 255, 255)
                let index = oy * outWidth + ox
                let count = Int(coverage[index])
                if count > 0 {
                    let full = areaY * Self.area(ox, r, width)
                    let alpha = min(count, full) * 256 / full
                    var ink: (UInt8, UInt8, UInt8) = (0, 0, 0)
                    if let foreground {
                        ink = foreground.color(foregroundRow + foregroundColumns[ox])
                    } else if let palette, !blitIndex.isEmpty {
                        ink = palette.color(forBlit: Int(blitIndex[index]))
                    } else if let first = colors.first {
                        ink = first
                    }
                    func mix(_ back: UInt8, _ front: UInt8) -> UInt8 {
                        UInt8((Int(back) * (256 - alpha) + Int(front) * alpha) >> 8)
                    }
                    color = (mix(color.0, ink.0), mix(color.1, ink.1), mix(color.2, ink.2))
                }
                rgb[index * 4] = color.0
                rgb[index * 4 + 1] = color.1
                rgb[index * 4 + 2] = color.2
            }
        }
        return try Self.image(rgb, width: outWidth, height: outHeight, components: 4)
    }

    /// Сколько пикселей страницы попадает в точку результата по одной оси.
    private static func area(_ index: Int, _ r: Int, _ limit: Int) -> Int {
        max(1, min(r, limit - index * r))
    }

    /// Фон или цвет переднего плана: IW44 (прогрессивные куски) или JPEG.
    private func raster(_ form: IFFChunk, iw44: String, jpeg: String, pageWidth: Int, pageHeight: Int, reduction r: Int) throws -> Raster? {
        let chunks = form.children(iw44)
        if !chunks.isEmpty {
            let image = IW44Image()
            for chunk in chunks {
                do {
                    try image.append(bytes(chunk))
                } catch {
                    // Недокачанный хвост прогрессивной картинки — показываем, что успели.
                    if image.width == 0 { throw error }
                    break
                }
            }
            let fullWidth = image.width
            let fullHeight = image.height
            let scale = Self.subsampling(page: pageWidth, image: fullWidth)
            // Шаг восстановления — степень двойки не больше уменьшения относительно картинки.
            var step = 1
            while step * 2 <= r / scale, step < 16 { step *= 2 }
            guard let pixels = image.rgb(subsample: step) else { return nil }
            return Raster(width: pixels.width, height: pixels.height, pixels: pixels.pixels, step: step,
                          bottomAnchored: true, fullHeight: fullHeight, scale: scale)
        }
        if let chunk = form.child(jpeg) {
            let data = Data(bytes(chunk))
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let width = image.width, height = image.height
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            var rgb = [UInt8](repeating: 0, count: width * height * 3)
            for index in 0..<(width * height) {
                rgb[index * 3] = pixels[index * 4]
                rgb[index * 3 + 1] = pixels[index * 4 + 1]
                rgb[index * 3 + 2] = pixels[index * 4 + 2]
            }
            return Raster(width: width, height: height, pixels: rgb, step: 1, bottomAnchored: false, fullHeight: height,
                          scale: Self.subsampling(page: pageWidth, image: width))
        }
        return nil
    }

    /// Во сколько раз слой мельче страницы: фон обычно в 3 раза, цвет букв — в 12.
    static func subsampling(page: Int, image: Int) -> Int {
        guard image > 0 else { return 1 }
        for factor in 1...12 where (page + factor - 1) / factor == image { return factor }
        return max(1, (page + image / 2) / image)
    }

    private static func image(_ pixels: [UInt8], width: Int, height: Int, components: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * components,
                                  bytesPerRow: width * components,
                                  space: components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: components == 1 ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw DjVuError.corrupted("картинка не собирается") }
        return image
    }

    private func rotate(_ image: CGImage, by degrees: Int) -> CGImage {
        guard degrees != 0 else { return image }
        let swap = degrees % 180 != 0
        let width = swap ? image.height : image.width
        let height = swap ? image.width : image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(degrees) * .pi / 180)
        context.draw(image, in: CGRect(x: -CGFloat(image.width) / 2, y: -CGFloat(image.height) / 2,
                                       width: CGFloat(image.width), height: CGFloat(image.height)))
        return context.makeImage() ?? image
    }
}

/// Слой-картинка (фон или цвет букв), возможно восстановленный с шагом.
struct Raster {
    let width: Int
    let height: Int
    /// RGB по три байта.
    let pixels: [UInt8]
    /// Шаг сетки восстановления IW44 (1 — все пиксели).
    let step: Int
    /// Сетка IW44 привязана к нижней строке картинки.
    let bottomAnchored: Bool
    let fullHeight: Int
    /// Во сколько раз слой мельче страницы.
    let scale: Int

    /// Столбец слоя для столбца страницы.
    func column(x: Int) -> Int { min(x / scale / step, width - 1) }

    /// Начало строки слоя (в пикселях) для строки страницы (сверху).
    func rowStart(y: Int) -> Int {
        let imageY = y / scale
        let row: Int
        if bottomAnchored {
            let fromBottom = max(0, fullHeight - 1 - imageY)
            row = max(0, height - 1 - fromBottom / step)
        } else {
            row = min(imageY / step, height - 1)
        }
        return row * width
    }

    /// Цвет в точке страницы (x, y — пиксели страницы сверху слева).
    func color(x: Int, y: Int) -> (UInt8, UInt8, UInt8) { color(rowStart(y: y) + column(x: x)) }

    @inline(__always)
    func color(_ pixel: Int) -> (UInt8, UInt8, UInt8) { (pixels[pixel * 3], pixels[pixel * 3 + 1], pixels[pixel * 3 + 2]) }
}

/// Палитра переднего плана (FGbz): цвета (в файле — B, G, R) и, если есть,
/// номер цвета для каждого символа маски по порядку их появления на странице.
struct Palette {
    let colors: [(UInt8, UInt8, UInt8)]
    let indices: [Int]

    init?(_ bytes: [UInt8]) {
        var reader = ByteReader(bytes)
        guard let version = reader.uint8(), version & 0x7F == 0, let count = reader.uint16() else { return nil }
        var colors: [(UInt8, UInt8, UInt8)] = []
        for _ in 0..<count {
            guard let bgr = reader.bytes(3) else { return nil }
            let base = bgr.startIndex
            colors.append((bgr[base + 2], bgr[base + 1], bgr[base]))
        }
        var indices: [Int] = []
        if version & 0x80 != 0, let blits = reader.uint24(),
           let packed = try? BZZ.decode(bytes[reader.offset...]) {
            var inner = ByteReader(packed)
            for _ in 0..<blits { indices.append(inner.uint16() ?? 0) }
        }
        self.colors = colors
        self.indices = indices
    }

    func color(forBlit blit: Int) -> (UInt8, UInt8, UInt8) {
        guard blit >= 0, blit < indices.count else { return colors.first ?? (0, 0, 0) }
        let index = indices[blit]
        return index < colors.count ? colors[index] : (0, 0, 0)
    }
}
