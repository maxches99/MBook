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

/// Лента (манхва, вебтун, ADR-076): страницы встык по ширине экрана, сплошная прокрутка.
/// В памяти — только страницы на экране и рядом: ушедшая с экрана отпускает картинку.
/// Место — страница у верхнего края и доля её высоты; сообщается, когда страница
/// сменилась или сдвиг заметный, а не на каждый кадр прокрутки.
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
    let onLocation: (StripLocation) -> Void
    var onTap: () -> Void = {}

    @State private var discovered: [Int: CGSize] = [:]
    @State private var reported: StripLocation?
    @State private var restored = false
    /// Точное место на каждый кадр прокрутки — без перерисовки ленты; отдаётся, когда
    /// лента уходит с экрана (закрыли книгу, сменили режим).
    @State private var latest = LatestLocation()
    @Environment(\.displayScale) private var displayScale

    private static let space = "comic-strip"

    public init(count: Int, sizes: [CGSize?], key: String, load: @escaping @Sendable (Int) async -> Data?, enhance: Bool = false,
                start: StripLocation, jump: Binding<StripLocation?>, onLocation: @escaping (StripLocation) -> Void,
                onTap: @escaping () -> Void = {}) {
        self.count = count
        self.sizes = sizes
        self.key = key
        self.load = load
        self.enhance = enhance
        self.start = start
        _jump = jump
        self.onLocation = onLocation
        self.onTap = onTap
    }

    private func size(_ index: Int) -> CGSize? {
        discovered[index] ?? (sizes.indices.contains(index) ? sizes[index] : nil)
    }

    public var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<count, id: \.self) { index in
                            let height = ComicStrip.height(of: size(index), width: geometry.size.width)
                            StripPage(key: "\(key)/\(index)", load: { await load(index) },
                                      width: geometry.size.width * displayScale, knownSize: size(index), enhance: enhance) { found in
                                if discovered[index] == nil { discovered[index] = found }
                            }
                            .frame(width: geometry.size.width, height: height)
                            .background {
                                GeometryReader { row in
                                    Color.clear.preference(key: StripFramesKey.self, value: [
                                        StripFrame(page: index, minY: row.frame(in: .named(Self.space)).minY, height: row.size.height),
                                    ])
                                }
                            }
                            .id(index)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .coordinateSpace(name: Self.space)
                .contentShape(Rectangle())
                .onTapGesture { onTap() }
                .onPreferenceChange(StripFramesKey.self) { frames in
                    MainActor.assumeIsolated { update(frames) }
                }
                .onAppear {
                    guard !restored else { return }
                    restored = true
                    let viewport = geometry.size
                    // Сначала лента должна разложиться — иначе прокрутке некуда.
                    Task { @MainActor in
                        await Task.yield()
                        scroll(proxy, to: start, viewport: viewport)
                    }
                }
                .onDisappear {
                    if let last = latest.value, last != reported { onLocation(last) }
                }
                .onChange(of: jump) { _, target in
                    guard let target else { return }
                    scroll(proxy, to: target, viewport: geometry.size)
                    jump = nil
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to location: StripLocation, viewport: CGSize) {
        guard (0..<count).contains(location.page) else { return }
        let height = ComicStrip.height(of: size(location.page), width: viewport.width)
        let anchor = ComicStrip.anchor(fraction: location.fraction, pageHeight: height, viewportHeight: viewport.height)
        proxy.scrollTo(location.page, anchor: UnitPoint(x: 0.5, y: anchor))
        reported = location
        // Якорь прокрутки считает от видимой области без безопасных зон, а место — от
        // верха экрана: после прокрутки сверяемся и один раз поправляем.
        latest.pending = nil
        guard location.fraction > 0, height > viewport.height else { return }
        let holder = latest
        Task { @MainActor in
            await Task.yield()
            holder.pending = .init(target: location, anchor: anchor, pageHeight: height, viewportHeight: viewport.height,
                                   proxy: proxy)
        }
    }

    private func update(_ frames: [StripFrame]) {
        if let pending = latest.pending, let frame = frames.first(where: { $0.page == pending.target.page }) {
            latest.pending = nil
            let actual = Double(-frame.minY / max(frame.height, 1))
            let k = Double(1 - pending.viewportHeight / pending.pageHeight)
            if k > 0, abs(actual - pending.target.fraction) * Double(frame.height) > 2 {
                let shift = actual - Double(pending.anchor) * k
                let corrected = min(max((pending.target.fraction - shift) / k, 0), 1)
                pending.proxy.scrollTo(pending.target.page, anchor: UnitPoint(x: 0.5, y: corrected))
                return
            }
        }
        guard restored, let location = ComicStrip.location(frames: frames.map { ($0.page, $0.minY, $0.height) }, top: 0)
        else { return }
        latest.value = location
        if let reported, reported.page == location.page, abs(reported.fraction - location.fraction) < 0.05 { return }
        reported = location
        onLocation(location)
    }
}

/// Последнее место в ленте — в обычном классе: запись не перерисовывает ленту.
@MainActor
final class LatestLocation {
    var value: StripLocation?
    /// Переход, который ещё надо сверить с тем, где лента встала на самом деле.
    struct Pending {
        var target: StripLocation
        var anchor: CGFloat
        var pageHeight: CGFloat
        var viewportHeight: CGFloat
        var proxy: ScrollViewProxy
    }
    var pending: Pending?
}

struct StripFrame: Equatable {
    var page: Int
    var minY: CGFloat
    var height: CGFloat
}

struct StripFramesKey: PreferenceKey {
    static let defaultValue: [StripFrame] = []
    static func reduce(value: inout [StripFrame], nextValue: () -> [StripFrame]) { value.append(contentsOf: nextValue()) }
}

/// Кусок ленты: картинка по ширине ленты, отпускается, когда ушла с экрана.
struct StripPage: View {
    let key: String
    let load: @Sendable () async -> Data?
    /// Ширина ленты в пикселях.
    let width: CGFloat
    let knownSize: CGSize?
    var enhance = false
    /// Размер страницы стал известен (у комикса из каталога — только после загрузки).
    var onSize: (CGSize) -> Void = { _ in }

    @State private var image: CGImage?
    @State private var enhanced: CGImage?

    var body: some View {
        ZStack {
            if let shown = enhanced ?? image {
                Image(decorative: shown, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color.black
                ProgressView().tint(.white)
            }
        }
        .clipped()
        .task(id: key) {
            let memoryKey = "\(key)@w\(Int(width))"
            if let known = ComicImageMemory.shared.image(memoryKey) {
                image = known
            } else {
                let load = load
                let width = width
                let knownSize = knownSize
                let result = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGSize)? in
                    guard let data = await load(), let size = ComicImageIO.pixelSize(data) ?? knownSize else { return nil }
                    let side = min(ComicImageIO.maxSide(for: size, width: min(width, size.width)), 16384)
                    return ComicImageIO.decode(data, maxSide: side).map { ($0, size) }
                }.value
                guard !Task.isCancelled, let (decoded, size) = result else { return }
                ComicImageMemory.shared.store(decoded, memoryKey)
                if knownSize == nil { onSize(size) }
                image = decoded
            }
            guard enhance, let data = await load() else { return }
            let result = await EnhancedPageCache.shared.image(data: data, viewport: CGSize(width: width, height: CGFloat.infinity))
            if !Task.isCancelled { enhanced = result }
        }
        .onDisappear {
            // Ушла с экрана — картинку отпускаем (в общем кэше она ещё полежит).
            image = nil
            enhanced = nil
        }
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
