import MBookDomain
import MBookReader
import SwiftUI

// Общие куски просмотра комиксов (ADR-076): лента для вебтунов, страница с обрезкой
// полей и улучшением слабого скана, переключатели. Ими пользуются просмотрщик полки на
// iPhone и iPad, `MacComicView` на Mac и листание комиксов из каталога и источников.

/// Раскодированные страницы комиксов — с общим потолком: лента и листание держат в
/// памяти только то, что на экране и рядом, остальное раскодируется заново (ADR-068).
/// Сбрасывается по `MemoryPressure`.
final class ComicImageMemory: @unchecked Sendable {
    static let shared = ComicImageMemory()

    private final class Box {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Box>()
    private var token: MemoryPressure.Token?

    private init() {
        // Четыре-пять страниц 2400 × 3600 или пара десятков кусков ленты.
        cache.totalCostLimit = 160 << 20
        cache.countLimit = 40
        token = MemoryPressure.shared.observe { [weak self] _ in self?.removeAll() }
    }

    func removeAll() { cache.removeAllObjects() }

    func image(_ key: String) -> CGImage? { cache.object(forKey: key as NSString)?.image }

    func store(_ image: CGImage, _ key: String) {
        cache.setObject(Box(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }
}

/// Страница комикса для листания: раскодирована не больше `maxSide` пикселей, показана
/// её часть `source` (обрезка полей, половина разворота), вписана в отведённое место.
/// Улучшение слабого скана — в фоне: сначала исходная, потом подменяется.
public struct ComicPageImage: View {
    let key: String
    let load: @Sendable () async -> Data?
    var source = CGRect(x: 0, y: 0, width: 1, height: 1)
    var enhance = false
    var maxSide: CGFloat = 8192
    /// Область показа в пикселях — от неё зависит, нужно ли улучшать.
    var viewport: CGSize = .zero

    @State private var image: CGImage?
    @State private var enhanced: CGImage?
    @State private var failed = false

    public init(key: String, load: @escaping @Sendable () async -> Data?, source: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                enhance: Bool = false, maxSide: CGFloat = 8192, viewport: CGSize = .zero) {
        self.key = key
        self.load = load
        self.source = source
        self.enhance = enhance
        self.maxSide = maxSide
        self.viewport = viewport
    }

    public var body: some View {
        ZStack {
            if let shown = enhanced ?? image {
                Image(decorative: ComicImageIO.crop(shown, to: source), scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task(id: key) {
            let memoryKey = "\(key)@\(Int(maxSide))"
            if let known = ComicImageMemory.shared.image(memoryKey) {
                image = known
                return
            }
            let load = load
            let maxSide = maxSide
            let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let data = await load() else { return nil }
                return ComicImageIO.decode(data, maxSide: maxSide)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded { ComicImageMemory.shared.store(decoded, memoryKey) }
            image = decoded
            failed = decoded == nil
        }
        .task(id: enhance ? "\(key)|\(Int(viewport.width))x\(Int(viewport.height))" : "") {
            enhanced = nil
            guard enhance, viewport.width > 0, viewport.height > 0, let data = await load() else { return }
            // Видна часть страницы — значит, сама страница показывается крупнее.
            let full = CGSize(width: viewport.width / max(source.width, 0.1), height: viewport.height / max(source.height, 0.1))
            let result = await EnhancedPageCache.shared.image(data: data, viewport: full)
            if !Task.isCancelled { enhanced = result }
        }
    }
}

// MARK: - Лента

/// Приближение ленты с клавиатуры: ⌘+, ⌘−, ⌘0 (и +, −, 0 там, где ими уже приближают).
public enum StripZoomCommand: Equatable, Sendable {
    case zoomIn, zoomOut, reset
}

/// Лента (манхва, вебтун, ADR-076): страницы встык по ширине экрана, сплошная прокрутка.
/// В памяти — только страницы на экране и рядом: ушедшая с экрана отпускает картинку.
/// Место — страница у верхнего края и доля её высоты; сообщается, когда страница
/// сменилась или сдвиг заметный, а не на каждый кадр прокрутки.
///
/// Щипок приближает всю ленту (1×–4×), двойной тап — 1× ↔ 2×; приближенные страницы
/// раскодируются подробнее. Прокрутка — `UIScrollView` и `NSScrollView` с приближением
/// (`ComicStripScroll.swift`): у SwiftUI-прокрутки на iOS 17 и macOS 14 нет ни
/// приближения, ни сдвига в точку.
public struct ComicStripView: View {
    let count: Int
    let sizes: [CGSize?]
    /// Ключ книги для кэшей (хеш файла или «pse-…»).
    let key: String
    let load: @Sendable (Int) async -> Data?
    var enhance = false
    let start: StripLocation
    /// Перейти к месту (ползунок, оглавление); после перехода сбрасывается.
    @Binding var jump: StripLocation?
    /// Приблизить или отдалить с клавиатуры; после выполнения сбрасывается.
    @Binding var command: StripZoomCommand?
    let onLocation: (StripLocation) -> Void
    var onTap: () -> Void = {}
    /// Перевод реплик поверх страниц (ADR-091).
    var translation: ComicTranslationController?

    @State private var controller = StripController()
    @Environment(\.displayScale) private var displayScale

    public init(count: Int, sizes: [CGSize?], key: String, load: @escaping @Sendable (Int) async -> Data?, enhance: Bool = false,
                start: StripLocation, jump: Binding<StripLocation?>, command: Binding<StripZoomCommand?> = .constant(nil),
                onLocation: @escaping (StripLocation) -> Void, onTap: @escaping () -> Void = {},
                translation: ComicTranslationController? = nil) {
        self.count = count
        self.sizes = sizes
        self.key = key
        self.load = load
        self.enhance = enhance
        self.start = start
        _jump = jump
        _command = command
        self.onLocation = onLocation
        self.onTap = onTap
        self.translation = translation
    }

    public var body: some View {
        StripScrollHost(controller: controller, content: StripContent(
            count: count, sizes: sizes, key: key, load: load, enhance: enhance, start: start,
            displayScale: displayScale, onLocation: onLocation, onTap: onTap, translation: translation
        ))
        .background { shortcuts }
        .onDisappear { controller.flush() }
        .onChange(of: jump) { _, target in
            guard let target else { return }
            controller.scroll(to: target)
            jump = nil
        }
        .onChange(of: command) { _, command in
            guard let command else { return }
            controller.perform(command)
            self.command = nil
        }
    }

    /// ⌘+ / ⌘− / ⌘0 — невидимыми кнопками: так работают и на Mac, и с клавиатурой iPad.
    private var shortcuts: some View {
        ZStack {
            Button("Приблизить") { controller.perform(.zoomIn) }
                .keyboardShortcut("+", modifiers: .command)
            #if os(macOS)
            Button("Приблизить") { controller.perform(.zoomIn) }
                .keyboardShortcut("=", modifiers: .command)
            #endif
            Button("Отдалить") { controller.perform(.zoomOut) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Исходный масштаб") { controller.perform(.reset) }
                .keyboardShortcut("0", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Переключатели

/// Настройки просмотра комикса в меню (ADR-076). Что не к месту (половины разворота на
/// Mac, пары в ленте), не показывается.
public struct ComicSettingsToggles: View {
    @Binding var settings: ComicViewSettings
    var showsSplit = true
    var showsPairs = true
    var showsCrop = true

    public init(settings: Binding<ComicViewSettings>, showsSplit: Bool = true, showsPairs: Bool = true, showsCrop: Bool = true) {
        _settings = settings
        self.showsSplit = showsSplit
        self.showsPairs = showsPairs
        self.showsCrop = showsCrop
    }

    public var body: some View {
        Toggle(isOn: Binding(get: { settings.strip ?? false }, set: { settings.strip = $0 })) {
            Label("Лентой", systemImage: "rectangle.grid.1x2")
        }
        let isStrip = settings.strip ?? false
        if showsCrop, !isStrip {
            Toggle(isOn: $settings.cropMargins) { Label("Обрезать поля", systemImage: "crop") }
        }
        Toggle(isOn: $settings.enhance) { Label("Улучшать слабые сканы", systemImage: "wand.and.stars") }
        if !isStrip {
            if showsSplit {
                Toggle(isOn: $settings.splitSpreads) { Label("Разворот половинами", systemImage: "rectangle.split.2x1") }
            }
            if showsPairs {
                Toggle(isOn: $settings.coverAlone) { Label("Обложка отдельно", systemImage: "book.closed") }
                Toggle(isOn: $settings.shiftPairs) { Label("Сдвинуть пары", systemImage: "arrow.left.and.right") }
            }
        }
    }
}

/// Предложение читать лентой: у книги высокие узкие страницы, а режим ещё не выбирали.
public struct WebtoonSuggestion: View {
    let onAccept: () -> Void
    let onDecline: () -> Void

    public init(onAccept: @escaping () -> Void, onDecline: @escaping () -> Void) {
        self.onAccept = onAccept
        self.onDecline = onDecline
    }

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.grid.1x2")
            Text("Похоже на вебтун. Читать лентой?")
                .font(.callout)
            Button("Лентой", action: onAccept)
                .buttonStyle(.borderedProminent)
            Button("Нет", action: onDecline)
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .padding(12)
    }
}
