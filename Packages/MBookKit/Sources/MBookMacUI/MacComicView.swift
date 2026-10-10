#if os(macOS)
import AppKit
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookReader
import SwiftUI

/// Комикс на Mac: картинка на всё окно, в широком окне — разворот, широкая
/// картинка — одна. Манга листается зеркально: ←, клик слева — вперёд, а первая
/// страница разворота — правая. По кадрам (ADR-071): стрелки и клик у края ведут от
/// кадра к кадру с плавным приближением, двойной клик и Esc — страница целиком.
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

    public init(record: BookRecord, document: ComicDocument, store: LibraryStore) {
        self.record = record
        self.document = document
        self.store = store
        let start = min(max(record.locator?.spineIndex ?? 0, 0), max(document.spine.count - 1, 0))
        _page = State(initialValue: start)
        _step = State(initialValue: GuidedStep(page: start))
        _rightToLeft = State(initialValue: record.rightToLeft ?? (document.pageProgression == .rightToLeft))
    }

    private func screens(for size: CGSize) -> [[Int]] {
        // По кадрам — страница одна: в развороте кадры двух страниц не разобрать.
        PageSpreads.screens(sizes: document.pageSizes, spread: !guided && PageSpreads.wantsSpread(in: size))
    }

    public var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let screens = screens(for: geometry.size)
                let area = pages(screens[PageSpreads.screen(containing: page, in: screens)])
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
            HStack {
                Button { turn(forward: rightToLeft) } label: { Image(systemName: "chevron.left") }
                    .disabled(!guided && target(forward: rightToLeft) == nil)
                Text("\(page + 1) из \(document.spine.count)").monospacedDigit()
                if guided, let panel = step.panel, step.page == page {
                    Text("кадр \(panel + 1) из \(panelList(page).count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Button { turn(forward: !rightToLeft) } label: { Image(systemName: "chevron.right") }
                    .disabled(!guided && target(forward: !rightToLeft) == nil)
                Spacer()
                Toggle(isOn: $guided) { Label("По кадрам", systemImage: "rectangle.split.2x2") }
                    .toggleStyle(.button)
                    .help("Листать по кадрам с приближением (G); двойной клик или Esc — страница целиком")
                Toggle("Справа налево", isOn: $rightToLeft)
                    .toggleStyle(.checkbox)
                    .help("Манга: листать справа налево, в развороте первая страница — правая")
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.rightArrow) { turn(forward: !rightToLeft); return .handled }
        .onKeyPress(.leftArrow) { turn(forward: rightToLeft); return .handled }
        .onKeyPress(.space) { turn(forward: true); return .handled }
        .onKeyPress(.escape) {
            guard guided, step.panel != nil else { return .ignored }
            showWholePage()
            return .handled
        }
        // G (и та же клавиша в русской раскладке) — включить или выключить кадры.
        .onKeyPress(characters: CharacterSet(charactersIn: "gGпП")) { _ in
            guided.toggle()
            return .handled
        }
        .onChange(of: rightToLeft) { _, new in
            let store = store
            let id = record.id
            Task { await store.setRightToLeft(bookID: id, new) }
            if guided { showWholePage() }
        }
        .onChange(of: guided) { _, _ in
            step = GuidedStep(page: page)
            zoom = 1
            offset = .zero
        }
        .task(id: guided ? page : -1) {
            // Кадры текущей страницы и соседних — заранее, в фоне.
            guard guided else { return }
            for index in [page, page + 1, page - 1] where document.spine.indices.contains(index) {
                await ensurePanels(index)
            }
        }
        .navigationTitle(record.title)
    }

    /// Страницы экрана рядом, одной высоты; у манги первая — справа.
    private func pages(_ screen: [Int]) -> some View {
        HStack(spacing: 0) {
            ForEach(rightToLeft ? screen.reversed() : screen, id: \.self) { index in
                if let image = images.image(index, in: document) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            }
        }
    }

    /// Первая страница соседнего экрана по книге; nil — дальше некуда.
    private func target(forward: Bool) -> Int? {
        let screens = screens(for: size)
        let index = PageSpreads.screen(containing: page, in: screens) + (forward ? 1 : -1)
        return screens.indices.contains(index) ? screens[index][0] : nil
    }

    private func turn(forward: Bool) {
        if guided { return guidedTurn(forward: forward) }
        guard let target = target(forward: forward) else { return }
        setPage(target)
    }

    private func setPage(_ target: Int) {
        page = target
        var locator = ReadingLocator(spineIndex: target, characterOffset: 0)
        locator.progression = document.spine.count > 1 ? Double(target) / Double(document.spine.count - 1) : 1
        let store = store
        let id = record.id
        Task { await store.updateProgress(bookID: id, locator: locator) }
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

    /// Приблизить кадр шага к центру окна; без кадра — страница целиком.
    private func refocus(animated: Bool) {
        guard guided else { return }
        var target: (zoom: CGFloat, offset: CGSize) = (1, .zero)
        if let panel = step.panel, step.page == page, let found = panels[page] {
            let list = found.panels(rightToLeft: rightToLeft)
            if list.indices.contains(panel) {
                let imageSize = document.pageSizes[page] ?? found.imageSize
                target = GuidedNavigation.focus(on: list[panel], imageSize: imageSize, in: size)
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
}

/// Несколько последних раскодированных страниц: `NSImage` держит раскодированное у себя,
/// и смена увеличения (каждый шаг по кадрам) не раскодирует страницу заново.
@MainActor
final class ComicImageCache {
    private var images: [Int: NSImage] = [:]
    private var order: [Int] = []
    private let limit = 4

    func image(_ index: Int, in document: ComicDocument) -> NSImage? {
        if let image = images[index] { return image }
        guard let data = document.image(at: index), let image = NSImage(data: data) else { return nil }
        images[index] = image
        order.append(index)
        while order.count > limit { images[order.removeFirst()] = nil }
        return image
    }
}
#endif
