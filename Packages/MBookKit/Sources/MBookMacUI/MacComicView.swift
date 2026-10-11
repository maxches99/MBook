#if os(macOS)
import AppKit
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookReader
import MBookSharedUI
import SwiftUI

/// Комикс на Mac: картинка на всё окно, в широком окне — разворот, широкая
/// картинка — одна. Манга листается зеркально: ←, клик слева — вперёд, а первая
/// страница разворота — правая. По кадрам (ADR-071): стрелки и клик у края ведут от
/// кадра к кадру с плавным приближением, двойной клик и Esc — страница целиком.
/// Лента, обрезка полей, пары разворотов и улучшение слабых сканов — ADR-076; разворот
/// пополам на Mac не делится: окно и так вмещает его целиком.
public struct MacComicView: View {
    let record: BookRecord
    let document: ComicDocument
    let store: LibraryStore
    @State private var page: Int
    @State private var rightToLeft: Bool
    /// Размер области страниц — от него зависит, есть ли разворот.
    @State private var size: CGSize = .zero
    @FocusState private var focused: Bool
    /// Последние показанные страницы: картинка не раскодируется на каждый `body`.
    @State private var images = ComicImageCache()

    /// Режим по кадрам помнится для всех комиксов (как на iPhone).
    @AppStorage("comic.guidedView") private var guided = false
    /// Кадр на экране; `panel == nil` — страница целиком.
    @State private var step = GuidedStep(page: 0)
    @State private var panels: [Int: PagePanels] = [:]
    @State private var unavailable: Set<Int> = []
    @State private var isStepping = false
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero

    /// Лента, обрезка, пары, улучшение — у книги и серии (ADR-076).
    @State private var settings: ComicViewSettings
    /// Найденные поля страниц (доли картинки); нет ключа — ещё не искали или полей нет.
    @State private var crops: [Int: CGRect] = [:]
    @State private var stripJump: StripLocation?
    @State private var stripStart: StripLocation
    /// Перевод реплик (ADR-091).
    @State private var translation: ComicTranslationController
    @Environment(\.displayScale) private var displayScale

    public init(record: BookRecord, document: ComicDocument, store: LibraryStore) {
        self.record = record
        self.document = document
        self.store = store
        let start = min(max(record.locator?.spineIndex ?? 0, 0), max(document.spine.count - 1, 0))
        _page = State(initialValue: start)
        _step = State(initialValue: GuidedStep(page: start))
        _rightToLeft = State(initialValue: record.rightToLeft ?? (document.pageProgression == .rightToLeft))
        _settings = State(initialValue: ComicSettingsStore().settings(book: record.contentHash, series: record.series))
        _stripStart = State(initialValue: record.locator.map { StripLocation(locator: $0, pageCount: document.spine.count) }
            ?? StripLocation(page: start))
        let translation = ComicTranslationController(
            bookKey: record.contentHash, bookLanguage: record.language, pageCount: document.spine.count,
            rightToLeft: record.rightToLeft ?? (document.pageProgression == .rightToLeft),
            load: { [document] index in document.image(at: index) }
        )
        translation.checkAvailability = ComicTranslationHost.availability
        _translation = State(initialValue: translation)
    }

    /// Страницы на экране — для перевода: разворот переводится целиком.
    private var visiblePages: [Int] {
        guard !isStrip else { return [page] }
        let screens = screens(for: size)
        guard !screens.isEmpty else { return [page] }
        return screens[PageSpreads.screen(containing: page, in: screens)]
    }

    private var isStrip: Bool { settings.strip ?? false }

    private func screens(for size: CGSize) -> [[Int]] {
        // По кадрам — страница одна: в развороте кадры двух страниц не разобрать.
        let options = ComicSpreads.Options(spread: !guided && PageSpreads.wantsSpread(in: size), coverAlone: settings.coverAlone,
                                           shift: settings.shiftPairs, rightToLeft: rightToLeft)
        return ComicSpreads.screens(sizes: document.pageSizes, options: options).map { $0.map(\.page) }
    }

    /// Что показывать от страницы: без полей, если их обрезают.
    private func source(_ index: Int) -> CGRect {
        (settings.cropMargins ? crops[index] : nil) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if isStrip {
                ComicStripView(count: document.spine.count, sizes: document.pageSizes, key: record.contentHash,
                               load: { [document] index in document.image(at: index) }, enhance: settings.enhance,
                               start: stripStart, jump: $stripJump,
                               onLocation: { location in
                                   page = location.page
                                   save(location.locator(pageCount: document.spine.count))
                               },
                               translation: translation)
                .background(Color.black)
            } else {
                pagedArea
            }
            bottomBar
        }
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                if settings.strip == nil, ComicStrip.looksLikeWebtoon(document.pageSizes) {
                    WebtoonSuggestion(onAccept: { setStrip(true) }, onDecline: { setStrip(false) })
                }
                ComicTranslationStatus(controller: translation)
            }
        }
        .modifier(ComicTranslationHost(controller: translation) { [record, store] inspection in
            await ComicTranslationVocabulary.add(inspection, record: record, store: store)
        })
        .onChange(of: visiblePages, initial: true) { _, pages in translation.focus(pages) }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.rightArrow) { turn(forward: isStrip || !rightToLeft); return .handled }
        .onKeyPress(.leftArrow) { turn(forward: !isStrip && rightToLeft); return .handled }
        .onKeyPress(.downArrow) {
            guard isStrip else { return .ignored }
            turn(forward: true)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard isStrip else { return .ignored }
            turn(forward: false)
            return .handled
        }
        .onKeyPress(.space) { turn(forward: true); return .handled }
        .onKeyPress(.escape) {
            guard guided, step.panel != nil else { return .ignored }
            showWholePage()
            return .handled
        }
        // G (и та же клавиша в русской раскладке) — включить или выключить кадры.
        .onKeyPress(characters: CharacterSet(charactersIn: "gGпП")) { _ in
            guard !isStrip else { return .ignored }
            guided.toggle()
            return .handled
        }
        .onChange(of: rightToLeft) { _, new in
            let store = store
            let id = record.id
            Task { await store.setRightToLeft(bookID: id, new) }
            translation.rightToLeft = new
            if guided { showWholePage() }
        }
        .onChange(of: guided) { _, _ in
            step = GuidedStep(page: page)
            zoom = 1
            offset = .zero
        }
        .onChange(of: settings) { old, new in
            ComicSettingsStore().save(new, book: record.contentHash, series: record.series)
            // Из ленты в листание и обратно — то же место.
            if old.strip != new.strip { stripStart = StripLocation(page: page) }
            refocus(animated: false)
        }
        .task(id: guided && !isStrip ? page : -1) {
            // Кадры текущей страницы и соседних — заранее, в фоне.
            guard guided, !isStrip else { return }
            for index in [page, page + 1, page - 1] where document.spine.indices.contains(index) {
                await ensurePanels(index)
            }
        }
        .task(id: settings.cropMargins && !isStrip ? page : -1) {
            guard settings.cropMargins, !isStrip else { return }
            for index in [page, page + 1, page - 1, page + 2] where document.spine.indices.contains(index) {
                await ensureCrop(index)
            }
        }
        .navigationTitle(record.title)
    }

    private var pagedArea: some View {
        GeometryReader { geometry in
            let screens = screens(for: geometry.size)
            let area = pages(screens[PageSpreads.screen(containing: page, in: screens)], in: geometry.size)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .scaleEffect(guided ? zoom : 1)
                .offset(guided ? offset : .zero)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .contentShape(Rectangle())
            Group {
                if guided {
                    area
                        .onTapGesture(count: 2) { showWholePage() }
                        .onTapGesture(coordinateSpace: .local) { location in
                            // По кадрам: левая и правая трети — шаг.
                            if location.x < geometry.size.width / 3 { guidedTurn(forward: rightToLeft) }
                            if location.x > geometry.size.width * 2 / 3 { guidedTurn(forward: !rightToLeft) }
                        }
                } else {
                    area.onTapGesture(coordinateSpace: .local) { location in
                        // Края окна листают, как в читалке; у манги — зеркально.
                        if location.x < geometry.size.width * 0.25 { turn(forward: rightToLeft) }
                        if location.x > geometry.size.width * 0.75 { turn(forward: !rightToLeft) }
                    }
                }
            }
            .onAppear { size = geometry.size }
            .onChange(of: geometry.size) { _, new in
                size = new
                refocus(animated: false)
            }
        }
        .background(Color.black)
    }

    private var bottomBar: some View {
        HStack {
            Button { turn(forward: isStrip ? false : rightToLeft) } label: {
                Image(systemName: isStrip ? "chevron.up" : "chevron.left")
            }
            .disabled(!guided && !isStrip && target(forward: rightToLeft) == nil)
            Text("\(page + 1) из \(document.spine.count)").monospacedDigit()
            if guided, !isStrip, let panel = step.panel, step.page == page {
                Text("кадр \(panel + 1) из \(panelList(page).count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button { turn(forward: isStrip ? true : !rightToLeft) } label: {
                Image(systemName: isStrip ? "chevron.down" : "chevron.right")
            }
            .disabled(!guided && !isStrip && target(forward: !rightToLeft) == nil)
            Spacer()
            if !isStrip {
                Toggle(isOn: $guided) { Label("По кадрам", systemImage: "rectangle.split.2x2") }
                    .toggleStyle(.button)
                    .help("Листать по кадрам с приближением (G); двойной клик или Esc — страница целиком")
            }
            Menu {
                ComicSettingsToggles(settings: $settings, showsSplit: false)
                Section { ComicTranslationToggle(controller: translation) }
            } label: {
                Label("Вид", systemImage: "slider.horizontal.3")
            }
            .fixedSize()
            .help("Лента, обрезка полей, развороты, улучшение слабых сканов, перевод реплик")
            Toggle("Справа налево", isOn: $rightToLeft)
                .toggleStyle(.checkbox)
                .help("Манга: листать справа налево, в развороте первая страница — правая")
        }
        .buttonStyle(.borderless)
        .padding(8)
    }

    /// Страницы экрана рядом, одной высоты; у манги первая — справа.
    private func pages(_ screen: [Int], in area: CGSize) -> some View {
        let viewport = CGSize(width: area.width * displayScale / CGFloat(max(screen.count, 1)), height: area.height * displayScale)
        return HStack(spacing: 0) {
            ForEach(rightToLeft ? screen.reversed() : screen, id: \.self) { index in
                if let image = images.image(index, in: document) {
                    MacComicPage(image: image, source: source(index), key: "\(record.contentHash)/\(index)",
                                 load: { [document] in document.image(at: index) },
                                 enhance: settings.enhance, viewport: viewport, page: index, translation: translation)
                }
            }
        }
    }

    private func setStrip(_ value: Bool) {
        settings.strip = value
    }

    private func save(_ locator: ReadingLocator) {
        let store = store
        let id = record.id
        Task { await store.updateProgress(bookID: id, locator: locator) }
    }

    /// Первая страница соседнего экрана по книге; nil — дальше некуда.
    private func target(forward: Bool) -> Int? {
        let screens = screens(for: size)
        let index = PageSpreads.screen(containing: page, in: screens) + (forward ? 1 : -1)
        return screens.indices.contains(index) ? screens[index][0] : nil
    }

    private func turn(forward: Bool) {
        if isStrip {
            // Лента: на страницу вперёд или к началу текущей (назад).
            let next = forward ? page + 1 : page - 1
            guard document.spine.indices.contains(next) else { return }
            stripJump = StripLocation(page: next)
            return
        }
        if guided { return guidedTurn(forward: forward) }
        guard let target = target(forward: forward) else { return }
        setPage(target)
    }

    private func setPage(_ target: Int) {
        page = target
        var locator = ReadingLocator(spineIndex: target, characterOffset: 0)
        locator.progression = document.spine.count > 1 ? Double(target) / Double(document.spine.count - 1) : 1
        save(locator)
    }

    // MARK: - По кадрам

    private func panelList(_ page: Int) -> [CGRect] {
        panels[page]?.panels(rightToLeft: rightToLeft) ?? []
    }

    private func guidedTurn(forward: Bool) {
        guard !isStepping else { return }
        if step.page != page { step = GuidedStep(page: page) }
        // Кадры страницы ещё ищутся — дождаться их, а не проскочить страницу.
        if forward, panels[page] == nil, !unavailable.contains(page) {
            isStepping = true
            let current = page
            Task {
                await ensurePanels(current)
                isStepping = false
                if panels[current] == nil { unavailable.insert(current) }
                guidedTurn(forward: true)
            }
            return
        }
        let known = panels
        let rightToLeft = rightToLeft
        let count: (Int) -> Int? = { known[$0]?.panels(rightToLeft: rightToLeft).count }
        let pageCount = document.spine.count
        guard let next = forward
            ? GuidedNavigation.next(from: step, pageCount: pageCount, panelCount: count)
            : GuidedNavigation.previous(from: step, pageCount: pageCount, panelCount: count) else { return }
        step = next
        if next.page != page {
            // Новая страница — сразу целиком (или сразу на последнем кадре, если назад).
            zoom = 1
            offset = .zero
            setPage(next.page)
        }
        refocus(animated: true)
    }

    private func showWholePage() {
        step = GuidedStep(page: page)
        refocus(animated: true)
    }

    /// Приблизить кадр шага к центру окна; без кадра — страница целиком. На странице
    /// без полей кадр пересчитывается в доли того, что видно.
    private func refocus(animated: Bool) {
        guard guided else { return }
        var target: (zoom: CGFloat, offset: CGSize) = (1, .zero)
        if let panel = step.panel, step.page == page, let found = panels[page] {
            let list = found.panels(rightToLeft: rightToLeft)
            if list.indices.contains(panel) {
                let shown = source(page)
                let imageSize = ComicCrop.size(document.pageSizes[page] ?? found.imageSize, showing: shown)
                target = GuidedNavigation.focus(on: ComicCrop.map(list[panel], into: shown), imageSize: imageSize, in: size)
            }
        }
        withAnimation(animated ? .easeInOut(duration: 0.35) : nil) {
            zoom = target.zoom
            offset = target.offset
        }
    }

    private func ensurePanels(_ index: Int) async {
        guard panels[index] == nil else { return }
        let document = document
        let result = await ComicPanelCache.shared.panels(book: record.contentHash, page: index) { document.image(at: index) }
        guard let result else { return }
        panels[index] = result
        unavailable.remove(index)
    }

    private func ensureCrop(_ index: Int) async {
        guard crops[index] == nil else { return }
        let document = document
        let result = await ComicCaches.margins.value(book: record.contentHash, page: index) { document.image(at: index) }
        if let crop = result?.crop {
            crops[index] = crop
            if index == page { refocus(animated: false) }
        }
    }
}

/// Страница на Mac: раскодированная сразу (из кэша последних), без полей, если их
/// обрезают; улучшенный скан подменяет исходный, когда будет готов.
struct MacComicPage: View {
    let image: CGImage
    let source: CGRect
    let key: String
    let load: @Sendable () -> Data?
    let enhance: Bool
    let viewport: CGSize
    let page: Int
    /// Реплики с переводом поверх страницы (ADR-091).
    let translation: ComicTranslationController

    @State private var enhanced: CGImage?

    var body: some View {
        Image(decorative: ComicImageIO.crop(enhanced ?? image, to: source), scale: 1)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .overlay { ComicTranslationOverlay(controller: translation, page: page, source: source) }
            .task(id: enhance ? "\(key)|\(Int(viewport.width))x\(Int(viewport.height))" : "") {
                enhanced = nil
                guard enhance, viewport.width > 0, let data = load() else { return }
                let full = CGSize(width: viewport.width / max(source.width, 0.1), height: viewport.height / max(source.height, 0.1))
                let result = await EnhancedPageCache.shared.image(data: data, viewport: full)
                if !Task.isCancelled { enhanced = result }
            }
    }
}

/// Несколько последних раскодированных страниц: смена увеличения (каждый шаг по кадрам)
/// не раскодирует страницу заново.
@MainActor
final class ComicImageCache {
    private var images: [Int: CGImage] = [:]
    private var order: [Int] = []
    private let limit = 4

    func image(_ index: Int, in document: ComicDocument) -> CGImage? {
        if let image = images[index] { return image }
        guard let data = document.image(at: index), let image = ComicImageIO.decode(data, maxSide: 8192) else { return nil }
        images[index] = image
        order.append(index)
        while order.count > limit { images[order.removeFirst()] = nil }
        return image
    }
}
#endif
