import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import MBookDomain
import UniformTypeIdentifiers
#if canImport(MetalFX)
import Metal
import MetalFX
#endif

/// Улучшение слабых сканов комиксов (ADR-076): страница заметно меньше экрана —
/// увеличить её до экрана системными средствами, без моделей и внешних библиотек.
///
/// Сначала Core Image гасит шум и «квадраты» JPEG (`CINoiseReduction`, умеренно), потом
/// увеличение: MetalFX (`MTLFXSpatialScaler`, пространственный апскейлер с повышением
/// резкости — там, где он есть: устройство с iOS 16+, Mac с Apple Silicon или AMD) или,
/// если его нет (симулятор iOS: в его SDK нет MetalFX), Core Image — Lanczos и умеренное
/// повышение резкости (`CISharpenLuminance`).
public enum ScanEnhancer {
    public enum Method: String, Sendable { case metalFX, coreImage }

    /// Улучшать, если страница показывается увеличенной хотя бы во столько раз.
    public static let threshold: CGFloat = 1.35
    /// Больше чем втрое не увеличиваем: из совсем мелкой картинки чуда не будет, а память — будет.
    public static let maxScale: CGFloat = 3
    /// Длинная сторона результата — не больше (вебтуны бывают в десятки тысяч точек).
    public static let maxSide: CGFloat = 8192

    /// Размер результата в пикселях или nil — улучшать не нужно. `viewport` — область
    /// показа в пикселях экрана; у ленты высота бесконечна (страница по ширине).
    public static func target(for pixelSize: CGSize, viewport: CGSize) -> CGSize? {
        guard pixelSize.width > 0, pixelSize.height > 0, viewport.width > 0, viewport.height > 0 else { return nil }
        let fit = min(viewport.width / pixelSize.width, viewport.height / pixelSize.height)
        guard fit >= threshold else { return nil }
        var scale = min(fit, maxScale)
        let side = max(pixelSize.width, pixelSize.height) * scale
        if side > maxSide { scale = maxSide / max(pixelSize.width, pixelSize.height) }
        guard scale >= threshold else { return nil }
        return CGSize(width: (pixelSize.width * scale).rounded(), height: (pixelSize.height * scale).rounded())
    }

    /// Каким способом увеличивается на этом устройстве.
    public static var preferredMethod: Method {
        #if canImport(MetalFX)
        if let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device) { return .metalFX }
        #endif
        return .coreImage
    }

    /// Улучшенная картинка размером `size`; nil — не получилось (тогда показывается исходная).
    public static func enhance(_ image: CGImage, to size: CGSize, method: Method = preferredMethod) -> CGImage? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0 else { return nil }
        let denoised = denoise(image)
        if method == .metalFX, let result = metalFX(denoised ?? image, width: width, height: height) { return result }
        return coreImage(denoised ?? image, width: width, height: height)
    }

    // MARK: - Core Image

    /// Общий контекст: создавать его на каждую страницу дорого. Сам `CIContext`
    /// потокобезопасен.
    nonisolated(unsafe) static let context = CIContext(options: [.cacheIntermediates: false])
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Шум скана и артефакты JPEG — умеренно, чтобы штриховка не расплылась.
    static func denoise(_ image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CINoiseReduction") else { return nil }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(0.015, forKey: "inputNoiseLevel")
        filter.setValue(0.3, forKey: kCIInputSharpnessKey)
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return context.createCGImage(output, from: input.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    static func coreImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let input = CIImage(cgImage: image)
        let scale = CGFloat(height) / CGFloat(image.height)
        let aspect = (CGFloat(width) / CGFloat(image.width)) / scale
        guard let lanczos = CIFilter(name: "CILanczosScaleTransform"), let sharpen = CIFilter(name: "CISharpenLuminance") else { return nil }
        lanczos.setValue(input, forKey: kCIInputImageKey)
        lanczos.setValue(scale, forKey: kCIInputScaleKey)
        lanczos.setValue(aspect, forKey: kCIInputAspectRatioKey)
        guard let scaled = lanczos.outputImage else { return nil }
        sharpen.setValue(scaled, forKey: kCIInputImageKey)
        sharpen.setValue(0.5, forKey: kCIInputSharpnessKey)
        sharpen.setValue(1.5, forKey: kCIInputRadiusKey)
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        guard let output = sharpen.outputImage?.cropped(to: extent) else { return nil }
        return context.createCGImage(output, from: extent, format: .RGBA8, colorSpace: colorSpace)
    }

    // MARK: - MetalFX

    static func metalFX(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        #if canImport(MetalFX)
        guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device),
              let queue = device.makeCommandQueue() else { return nil }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = image.width
        descriptor.inputHeight = image.height
        descriptor.outputWidth = width
        descriptor.outputHeight = height
        descriptor.colorTextureFormat = .rgba8Unorm
        descriptor.outputTextureFormat = .rgba8Unorm
        descriptor.colorProcessingMode = .perceptual
        guard let scaler = descriptor.makeSpatialScaler(device: device) else { return nil }

        // Вход — картинка, нарисованная в RGBA; выход — приватная текстура, её читает Core Image.
        let input = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width,
                                                             height: image.height, mipmapped: false)
        input.usage = scaler.colorTextureUsage
        let output = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height,
                                                              mipmapped: false)
        output.usage = scaler.outputTextureUsage
        output.storageMode = .private
        guard let source = device.makeTexture(descriptor: input), let target = device.makeTexture(descriptor: output),
              let rgba = rgbaBytes(image) else { return nil }
        rgba.withUnsafeBytes { buffer in
            source.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                           withBytes: buffer.baseAddress!, bytesPerRow: image.width * 4)
        }
        scaler.colorTexture = source
        scaler.outputTexture = target
        scaler.inputContentWidth = image.width
        scaler.inputContentHeight = image.height
        guard let commands = queue.makeCommandBuffer() else { return nil }
        scaler.encode(commandBuffer: commands)
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed,
              let result = CIImage(mtlTexture: target, options: [.colorSpace: colorSpace]) else { return nil }
        // У текстуры начало сверху, у Core Image — снизу.
        let flipped = result.oriented(.downMirrored)
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let metalContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        return metalContext.createCGImage(flipped, from: extent, format: .RGBA8, colorSpace: colorSpace)
        #else
        return nil
        #endif
    }

    static func rgbaBytes(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }
}

/// Улучшенные страницы на диске (ADR-076):
///
///     Caches/MBook/Enhanced/v1/<SHA-256 страницы>-<ширина>x<высота>.jpg
///
/// Ключ — хеш самих байтов страницы и размер результата: та же страница в другой книге
/// или из каталога не считается второй раз, другой экран — другой файл. Работа — в фоне
/// и по одной странице (это секунды процессора и десятки мегабайт), одновременные
/// просьбы сливаются. Мало свободной памяти — не улучшаем (покажется исходная). Кэш
/// расходный: при первом обращении за запуск старые файлы удаляются, пока их больше `limit`.
public actor EnhancedPageCache {
    public static let shared = EnhancedPageCache()
    static let formatVersion = 1

    public nonisolated let root: URL
    private let limit: Int
    private let method: ScanEnhancer.Method
    private let available: @Sendable () -> UInt64?
    private let minimumFreeMemory: UInt64
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var trimmed = false
    /// Сколько раз страница действительно улучшалась (для тестов).
    public private(set) var computed = 0

    public init(root: URL? = nil, limit: Int = 300 << 20, method: ScanEnhancer.Method = ScanEnhancer.preferredMethod,
                minimumFreeMemory: UInt64 = 200 << 20,
                available: @escaping @Sendable () -> UInt64? = ComicPanelCache.systemAvailable) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBook/Enhanced", isDirectory: true)
        self.root = base.appendingPathComponent("v\(Self.formatVersion)", isDirectory: true)
        self.limit = limit
        self.method = method
        self.minimumFreeMemory = minimumFreeMemory
        self.available = available
    }

    /// Улучшенная страница для области показа `viewport` (пиксели) или nil — не нужно
    /// (страница и так не меньше экрана), не вышло или не хватает памяти.
    public func image(data: Data, viewport: CGSize) async -> CGImage? {
        guard let size = ComicImageIO.pixelSize(data), let target = ScanEnhancer.target(for: size, viewport: viewport) else { return nil }
        if !trimmed {
            trimmed = true
            Self.trim(root: root, limit: limit)
        }
        let file = file(hash: Self.hash(data), size: target)
        let key = file.lastPathComponent
        if let running = inFlight[key] { return await running.value }
        if let stored = Self.read(file) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return stored
        }
        let task = Task<CGImage?, Never> { await self.run(data: data, target: target, file: file) }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    private func run(data: Data, target: CGSize, file: URL) async -> CGImage? {
        await acquire()
        defer { release() }
        if let free = available(), free < minimumFreeMemory { return nil }
        computed += 1
        let method = method
        let result = await Task.detached(priority: .utility) { () -> CGImage? in
            autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      let enhanced = ScanEnhancer.enhance(image, to: target, method: method) else { return nil }
                Self.write(enhanced, to: file)
                return enhanced
            }
        }.value
        return result
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    public nonisolated func file(hash: String, size: CGSize) -> URL {
        root.appendingPathComponent("\(hash)-\(Int(size.width))x\(Int(size.height)).jpg")
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func read(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func write(_ image: CGImage, to file: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = file.appendingPathExtension("part")
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.moveItem(at: temporary, to: file)
    }

    /// Удаляет самые давние файлы, пока их больше лимита.
    static func trim(root: URL, limit: Int) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys) else { return }
        var sized = files.map { file -> (url: URL, date: Date, size: Int) in
            let values = try? file.resourceValues(forKeys: Set(keys))
            return (file, values?.contentModificationDate ?? .distantPast, values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        var total = sized.reduce(0) { $0 + $1.size }
        sized.sort { $0.date < $1.date }
        for file in sized where total > limit {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }
}

/// Картинка страницы комикса через ImageIO: размер из заголовка и раскодирование сразу
/// нужного размера (полная страница в память не попадает, ADR-068).
public enum ComicImageIO {
    /// Размер картинки в пикселях (с учётом поворота из EXIF), без раскодирования.
    public static func pixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// Раскодировать не больше `maxSide` пикселей по длинной стороне (меньше картинки — как есть).
    public static func decode(_ data: Data, maxSide: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(Int(maxSide.rounded()), 64),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Длинная сторона, при которой ширина картинки размером `size` будет `width` пикселей.
    public static func maxSide(for size: CGSize?, width: CGFloat) -> CGFloat {
        guard let size, size.width > 0 else { return width * 1.5 }
        return width * max(size.width, size.height) / size.width
    }

    /// Часть картинки (доли); вся — та же картинка.
    public static func crop(_ image: CGImage, to rect: CGRect) -> CGImage {
        guard rect != CGRect(x: 0, y: 0, width: 1, height: 1) else { return image }
        let pixels = ComicCrop.pixels(rect, in: CGSize(width: image.width, height: image.height))
        guard pixels.width >= 1, pixels.height >= 1 else { return image }
        return image.cropping(to: pixels) ?? image
    }
}
