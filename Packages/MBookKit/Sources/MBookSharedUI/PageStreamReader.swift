import ImageIO
import MBookOPDS
import MBookReader
import SwiftUI

/// Комикс из каталога без скачивания (OPDS-PSE): страницы по одной с сервера,
/// кэш на диске, соседние — заранее. Место чтения — номер страницы; помним его
/// сами, а при первом открытии начинаем с того, что сообщил сервер (`pse:lastRead`).
/// Своё место — в профиле (ADR-074) по id источника и адресу потока: переезжает
/// на другие устройства. Старая закладка в UserDefaults читается, пока профиль
/// о потоке ничего не знает.
@MainActor
@Observable
final class PageStreamModel {
    let stream: OPDSPageStream
    let cache: PageStreamCache
    /// Текущая страница — она же позиция прокрутки.
    var position: Int?
    private let bookmarkKey: String
    /// Ключ места в профиле: id каталога или источника и канонический адрес потока.
    private let place: (source: String, url: String)?
    private let places: StreamPlaceStore

    convenience init(stream: OPDSPageStream, client: OPDSClient, catalogID: UUID) {
        self.init(cache: PageStreamCache(stream: stream, client: client),
                  place: (catalogID.uuidString, StreamPlace.canonical(stream.template)))
    }

    /// Любой постраничный поток — из каталога или глава источника по правилам.
    init(cache: PageStreamCache, place: (source: String, url: String)? = nil, places: StreamPlaceStore = .shared) {
        stream = cache.stream
        self.cache = cache
        self.place = place
        self.places = places
        bookmarkKey = "opds-pse." + cache.directory.lastPathComponent
        position = stream.startPage(local: Self.bookmark(bookmarkKey))
    }

    var current: Int { position ?? 0 }
    var count: Int { stream.count }

    func open() async {
        // Место из профиля — может быть, читали на другом устройстве.
        if let place, let saved = await places.place(source: place.source, url: place.url), let page = saved.page {
            let local = Self.bookmark(bookmarkKey)
            let start = stream.startPage(local: local.map { $0.date > saved.updatedAt ? $0 : (page, saved.updatedAt) } ?? (page, saved.updatedAt))
            if start != current { position = start }
        }
        await cache.prepare()
        await cache.prefetch(around: current)
    }

    func step(_ delta: Int) {
        let target = min(max(current + delta, 0), count - 1)
        guard target != current else { return }
        withAnimation(.easeOut(duration: 0.25)) { position = target }
    }

    func pageChanged() {
        let page = current
        UserDefaults.standard.set(["page": page, "date": Date().timeIntervalSince1970], forKey: bookmarkKey)
        if let place {
            let places = places
            Task { await places.setPage(page, source: place.source, url: place.url) }
        }
        Task { await cache.prefetch(around: page) }
    }

    private static func bookmark(_ key: String) -> (page: Int, date: Date)? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key),
              let page = saved["page"] as? Int, let date = saved["date"] as? Double else { return nil }
        return (page, Date(timeIntervalSince1970: date))
    }
}

struct PageStreamReader: View {
    let entry: OPDSEntry
    let session: CatalogSession
    let downloads: DownloadCenter
    let isInLibrary: Bool

    @State private var model: PageStreamModel

    init(entry: OPDSEntry, stream: OPDSPageStream, session: CatalogSession, downloads: DownloadCenter, isInLibrary: Bool) {
        self.entry = entry
        self.session = session
        self.downloads = downloads
        self.isInLibrary = isInLibrary
        _model = State(wrappedValue: PageStreamModel(stream: stream, client: session.client, catalogID: session.catalog.id))
    }

    var body: some View {
        ComicPagesView(model: model, title: entry.title) {
            if entry.preferredAcquisition != nil {
                // «Скачать на полку» — обычная загрузка файла, как из карточки.
                DownloadButton(entry: entry, catalog: session.catalog, downloads: downloads, isInLibrary: isInLibrary)
                    .help("Скачать на полку")
            }
        }
    }
}

/// Листание страниц комикса на весь экран: тап у края, стрелки, пробел.
/// Увеличение — щипком (к точке под пальцами), двойным тапом, клавишами `+ − 0`;
/// увеличенную страницу водят пальцем, и листание на это время выключено.
/// `actions` — кнопки справа в строке навигации. По кадрам (ADR-071): тап у края,
/// стрелки и пробел ведут от кадра к кадру с приближением, двойной тап — страница целиком.
struct ComicPagesView<Actions: View>: View {
    @Bindable var model: PageStreamModel
    let title: String
    @ViewBuilder var actions: () -> Actions

    @FocusState private var isFocused: Bool
    @Environment(\.dismiss) private var dismiss

    /// Увеличение текущей страницы и её сдвиг — зафиксированные после жеста.
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    /// Жест в процессе: увеличение и сдвиг поверх зафиксированных.
    @State private var liveZoom: CGFloat?
    @State private var liveOffset: CGSize?
    /// Размер страницы на экране — для клавиш увеличения.
    @State private var pageSize: CGSize = .zero

    /// По кадрам: режим помнится для всех комиксов, как в просмотрщике полки.
    @AppStorage("comic.guidedView") private var guided = false
    @State private var step = GuidedStep(page: 0)
    @State private var panels: [Int: PagePanels] = [:]
    @State private var unavailable: Set<Int> = []
    @State private var isStepping = false
    /// Кадр, к которому идём на новой странице, — когда прокрутка до неё закончится.
    @State private var pendingPanel: Int?

    static var maxZoom: CGFloat { 5 }
    static var doubleTapZoom: CGFloat { 2.5 }

    private var shownZoom: CGFloat { liveZoom ?? zoom }
    private var shownOffset: CGSize { liveOffset ?? offset }
    private var isZoomed: Bool { shownZoom > 1.01 }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(0..<model.count, id: \.self) { index in
                            let isCurrent = index == model.current
                            StreamPage(index: index, cache: model.cache, size: geometry.size, isZoomed: isCurrent && isZoomed)
                                .scaleEffect(isCurrent ? shownZoom : 1)
                                .offset(isCurrent ? shownOffset : .zero)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .clipped()
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { location in
                                    if guided { showWholePage() } else { toggleZoom(at: location, in: geometry.size) }
                                }
                                // Тап у левого или правого края листает, как в читалке.
                                .onTapGesture { location in
                                    if guided {
                                        if location.x < geometry.size.width / 3 {
                                            guidedTurn(forward: false)
                                        } else if location.x > geometry.size.width * 2 / 3 {
                                            guidedTurn(forward: true)
                                        }
                                        return
                                    }
                                    guard !isZoomed else { return }
                                    if location.x < geometry.size.width / 3 {
                                        model.step(-1)
                                    } else if location.x > geometry.size.width * 2 / 3 {
                                        model.step(1)
                                    }
                                }
                                .simultaneousGesture(magnify(in: geometry.size))
                                // Водить страницу — только увеличенную: иначе жест
                                // отнимет у прокрутки листание.
                                .gesture(pan(in: geometry.size), including: isZoomed ? .all : .subviews)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $model.position)
                .scrollIndicators(.hidden)
                .scrollDisabled(isZoomed)
                .onAppear { pageSize = geometry.size }
                .onChange(of: geometry.size) {
                    pageSize = geometry.size
                    refocus(animated: false)
                }
                // Иначе прокрутка добавляет отступ под строку навигации и
                // страница высотой в экран съезжает вниз.
                .ignoresSafeArea()
            }
            // Страница — на весь экран, строка навигации поверх неё.
            .ignoresSafeArea()
            .background(Color.black)
            .overlay(alignment: .bottom) {
                Group {
                    if guided, let panel = step.panel, step.page == model.current {
                        Text("\(model.current + 1) / \(model.count) · кадр \(panel + 1) из \(panelList(model.current).count)")
                    } else {
                        Text("\(model.current + 1) / \(model.count)")
                    }
                }
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
            }
            // Стрелки и пробел на Mac и с клавиатурой iPad.
            .focusable()
            .focusEffectDisabled()
            .focused($isFocused)
            .onKeyPress(.leftArrow) { turn(forward: false); return .handled }
            .onKeyPress(.rightArrow) { turn(forward: true); return .handled }
            .onKeyPress(.space) { turn(forward: true); return .handled }
            .onKeyPress(.escape) {
                guard guided, step.panel != nil else { return .ignored }
                showWholePage()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "+=")) { _ in
                setZoom(zoom * 1.5, keeping: .zero, in: pageSize); return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "-")) { _ in
                setZoom(zoom / 1.5, keeping: .zero, in: pageSize); return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "0")) { _ in
                resetZoom(animated: true); return .handled
            }
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Toggle(isOn: $guided) { Label("По кадрам", systemImage: "rectangle.split.2x2") }
                        .help("Листать по кадрам с приближением; двойной тап — страница целиком")
                }
                ToolbarItem(placement: .primaryAction) {
                    actions()
                }
            }
        }
        .onChange(of: model.position) {
            resetZoom()
            model.pageChanged()
            // Шаг по кадрам привёл на новую страницу — приблизить нужный кадр.
            step = GuidedStep(page: model.current, panel: pendingPanel)
            pendingPanel = nil
            refocus(animated: true)
        }
        .onChange(of: guided) {
            step = GuidedStep(page: model.current)
            resetZoom(animated: true)
        }
        .task(id: guided ? model.current : -1) {
            // Кадры текущей страницы и соседних — заранее, в фоне.
            guard guided else { return }
            for index in [model.current, model.current + 1, model.current - 1] where (0..<model.count).contains(index) {
                await ensurePanels(index)
            }
        }
        .task {
            isFocused = true
            await model.open()
        }
    }

    // MARK: - По кадрам

    private var panelKey: String { ComicPanelCache.streamKey(model.cache.directory) }

    private func panelList(_ page: Int) -> [CGRect] {
        panels[page]?.panels(rightToLeft: false) ?? []
    }

    private func turn(forward: Bool) {
        if guided { return guidedTurn(forward: forward) }
        resetZoom()
        model.step(forward ? 1 : -1)
    }

    private func guidedTurn(forward: Bool) {
        guard !isStepping else { return }
        let page = model.current
        if step.page != page { step = GuidedStep(page: page) }
        // Кадры страницы ещё ищутся (страница, может быть, ещё качается) — дождаться.
        if forward, panels[page] == nil, !unavailable.contains(page) {
            isStepping = true
            Task {
                await ensurePanels(page)
                isStepping = false
                if panels[page] == nil { unavailable.insert(page) }
                guidedTurn(forward: true)
            }
            return
        }
        let known = panels
        let count: (Int) -> Int? = { known[$0]?.panels(rightToLeft: false).count }
        guard let next = forward
            ? GuidedNavigation.next(from: step, pageCount: model.count, panelCount: count)
            : GuidedNavigation.previous(from: step, pageCount: model.count, panelCount: count) else { return }
        if next.page != page {
            pendingPanel = next.panel
            model.step(next.page - page)
        } else {
            step = next
            refocus(animated: true)
        }
    }

    private func showWholePage() {
        step = GuidedStep(page: model.current)
        resetZoom(animated: true)
    }

    /// Приблизить кадр шага к центру экрана; без кадра — страница целиком.
    private func refocus(animated: Bool) {
        guard guided else { return }
        guard let panel = step.panel, let found = panels[step.page], step.page == model.current else {
            resetZoom(animated: animated)
            return
        }
        let list = found.panels(rightToLeft: false)
        guard list.indices.contains(panel) else { return resetZoom(animated: animated) }
        let target = GuidedNavigation.focus(on: list[panel], imageSize: found.imageSize, in: pageSize, maxZoom: Self.maxZoom)
        withAnimation(animated ? .easeInOut(duration: 0.35) : nil) {
            zoom = target.zoom
            offset = target.offset
        }
    }

    private func ensurePanels(_ index: Int) async {
        guard panels[index] == nil else { return }
        let cache = model.cache
        let result = await ComicPanelCache.shared.panels(book: panelKey, page: index) { try? await cache.page(index) }
        guard let result else { return }
        panels[index] = result
        unavailable.remove(index)
    }

    // MARK: - Увеличение

    /// Щипок: точка под пальцами остаётся под пальцами.
    private func magnify(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let anchor = CGSize(
                    width: value.startLocation.x - size.width / 2,
                    height: value.startLocation.y - size.height / 2
                )
                let target = min(max(zoom * value.magnification, 0.8), Self.maxZoom * 1.2)
                liveZoom = target
                liveOffset = Self.offset(keeping: anchor, from: zoom, offset, to: target)
            }
            .onEnded { _ in
                let target = liveZoom ?? zoom
                liveZoom = nil
                withAnimation(.easeOut(duration: 0.2)) {
                    zoom = min(max(target, 1), Self.maxZoom)
                    offset = zoom <= 1.01 ? .zero : Self.clamp(liveOffset ?? offset, zoom: zoom, in: size)
                    if zoom <= 1.01 { zoom = 1 }
                }
                liveOffset = nil
            }
    }

    private func pan(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                liveOffset = Self.clamp(
                    CGSize(width: offset.width + value.translation.width, height: offset.height + value.translation.height),
                    zoom: zoom, in: size, slack: 40
                )
            }
            .onEnded { _ in
                let target = Self.clamp(liveOffset ?? offset, zoom: zoom, in: size)
                liveOffset = nil
                withAnimation(.easeOut(duration: 0.2)) { offset = target }
            }
    }

    private func toggleZoom(at location: CGPoint, in size: CGSize) {
        if isZoomed {
            resetZoom(animated: true)
        } else {
            let anchor = CGSize(width: location.x - size.width / 2, height: location.y - size.height / 2)
            setZoom(Self.doubleTapZoom, keeping: anchor, in: size)
        }
    }

    private func setZoom(_ target: CGFloat, keeping anchor: CGSize, in size: CGSize) {
        let target = min(max(target, 1), Self.maxZoom)
        withAnimation(.easeOut(duration: 0.25)) {
            offset = target <= 1.01 ? .zero
                : Self.clamp(Self.offset(keeping: anchor, from: zoom, offset, to: target), zoom: target, in: size)
            zoom = target <= 1.01 ? 1 : target
        }
    }

    private func resetZoom(animated: Bool = false) {
        guard zoom != 1 || offset != .zero else { return }
        withAnimation(animated ? .easeOut(duration: 0.25) : nil) {
            zoom = 1
            offset = .zero
        }
    }

    /// Сдвиг, при котором точка `anchor` (от центра экрана) остаётся на месте,
    /// когда увеличение меняется с `zoom` на `target`.
    nonisolated static func offset(keeping anchor: CGSize, from zoom: CGFloat, _ offset: CGSize, to target: CGFloat) -> CGSize {
        let ratio = target / zoom
        return CGSize(
            width: anchor.width - (anchor.width - offset.width) * ratio,
            height: anchor.height - (anchor.height - offset.height) * ratio
        )
    }

    /// Край страницы не отходит от края экрана; `slack` — пружинка во время жеста.
    nonisolated static func clamp(_ offset: CGSize, zoom: CGFloat, in size: CGSize, slack: CGFloat = 0) -> CGSize {
        let maxX = max(0, (zoom - 1) * size.width / 2) + slack
        let maxY = max(0, (zoom - 1) * size.height / 2) + slack
        return CGSize(width: min(max(offset.width, -maxX), maxX), height: min(max(offset.height, -maxY), maxY))
    }
}

/// Одна страница: картинка из кэша или сети, уменьшенная до размера экрана.
struct StreamPage: View {
    let index: Int
    let cache: PageStreamCache
    let size: CGSize
    /// Страницу увеличили: нужна картинка подробнее экранной, иначе она мылится.
    var isZoomed = false

    @State private var image: CGImage?
    @State private var detailed: CGImage?
    @State private var error: String?
    @State private var attempt = 0
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            if let image = detailed ?? image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityLabel("Страница \(index + 1)")
            } else if let error {
                VStack(spacing: 12) {
                    Label("Страница \(index + 1) не загрузилась", systemImage: "exclamationmark.triangle")
                        .font(.headline)
                    Text(error).font(.footnote).multilineTextAlignment(.center)
                    Button("Повторить") { attempt += 1 }
                        .buttonStyle(.bordered)
                }
                .foregroundStyle(.white)
                .padding(24)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) {
            error = nil
            do {
                let data = try await cache.page(index)
                let pixels = max(size.width, size.height) * displayScale
                image = await Task.detached(priority: .userInitiated) { Self.decode(data, maxPixels: pixels) }.value
                if image == nil { error = String(localized: "Сервер прислал не картинку.") }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
        .task(id: isZoomed) {
            // Подробная — только пока страницу разглядывают: она в разы тяжелее.
            guard isZoomed else {
                detailed = nil
                return
            }
            guard detailed == nil, image != nil, let data = try? await cache.page(index) else { return }
            let pixels = min(max(size.width, size.height) * displayScale * 3, 4096)
            detailed = await Task.detached(priority: .userInitiated) { Self.decode(data, maxPixels: pixels) }.value
        }
    }

    /// Картинка через ImageIO сразу нужного размера: оригиналы страниц бывают
    /// по несколько тысяч точек, а в памяти держим пару соседних.
    nonisolated static func decode(_ data: Data, maxPixels: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(Int(maxPixels), 512),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension View {
    /// Комикс — на весь экран iPhone; на Mac — лист размером с разворот.
    func comicReader<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented, content: content)
        #else
        sheet(isPresented: isPresented) {
            content().frame(minWidth: 640, idealWidth: 900, minHeight: 700, idealHeight: 1000)
        }
        #endif
    }

    /// То же, но по значению: смена значения (следующая глава) меняет содержимое
    /// без закрытия.
    func comicReader<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(iOS)
        fullScreenCover(item: item, content: content)
        #else
        sheet(item: item) { value in
            content(value).frame(minWidth: 640, idealWidth: 900, minHeight: 700, idealHeight: 1000)
        }
        #endif
    }
}
