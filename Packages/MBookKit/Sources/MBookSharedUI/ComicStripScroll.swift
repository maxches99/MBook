import MBookReader
import SwiftUI
#if os(iOS)
import UIKit
typealias StripPlatformView = UIView
#else
import AppKit
typealias StripPlatformView = NSView
#endif

// Прокрутка ленты комикса с приближением (ADR-076): на iOS — `UIScrollView`, на Mac —
// `NSScrollView` с увеличением. Страницы — свои виды, которые создаются, когда страница
// подходит к экрану, и отпускают картинку, когда уходит. Геометрия (раскладка, место,
// точка под пальцами, размер раскодирования) — в `StripLayout` и `StripZoom` в пакете.

/// Что ленте показывать — из SwiftUI в контроллер на каждое обновление.
struct StripContent {
    var count: Int
    var sizes: [CGSize?]
    var key: String
    var load: @Sendable (Int) async -> Data?
    var enhance: Bool
    var start: StripLocation
    var displayScale: CGFloat
    var onLocation: (StripLocation) -> Void
    var onTap: () -> Void
    /// Перевод реплик поверх страниц (ADR-091).
    var translation: ComicTranslationController?
}

#if os(iOS)
struct StripScrollHost: UIViewRepresentable {
    let controller: StripController
    let content: StripContent

    func makeUIView(context: Context) -> UIView { controller.makeView() }

    func updateUIView(_ view: UIView, context: Context) { controller.update(content) }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {}
}
#else
struct StripScrollHost: NSViewRepresentable {
    let controller: StripController
    let content: StripContent

    func makeNSView(context: Context) -> NSView { controller.makeView() }

    func updateNSView(_ view: NSView, context: Context) { controller.update(content) }
}
#endif

/// Лента: раскладка страниц, виды страниц у экрана, место, приближение.
@MainActor
final class StripController: NSObject {
    private var content: StripContent?
    private var layout: StripLayout?
    /// Размеры, которые стали известны после загрузки (у комикса из каталога).
    private var discovered: [Int: CGSize] = [:]
    private var tiles: [Int: StripTileView] = [:]
    /// Лента встала на начальное место — дальше место считается по прокрутке.
    private var restored = false
    /// Переход, пришедший до того, как лента разложилась.
    private var pendingJump: StripLocation?
    private var reported: StripLocation?
    /// Точное место на каждый сдвиг — отдаётся, когда лента уходит с экрана.
    private var latest: StripLocation?
    /// Сдвиг делаем сами (раскладка, начальное место) — не сообщать его как чтение.
    private var quiet = 0
    /// Ступень подробности видимых страниц; меняется, когда щипок закончился, а не на
    /// каждый кадр щипка.
    private var detail: CGFloat = 1

    #if os(iOS)
    private var scroll: StripUIScrollView?
    private let canvas = UIView()
    #else
    private var scroll: StripNSScrollView?
    private let canvas = StripCanvas()
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    #endif

    // MARK: - Виды

    #if os(iOS)
    func makeView() -> UIView {
        let scroll = StripUIScrollView()
        scroll.backgroundColor = .black
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = StripZoom.maxZoom
        scroll.bouncesZoom = true
        scroll.isDirectionalLockEnabled = true
        scroll.delegate = self
        scroll.addSubview(canvas)
        scroll.onLayout = { [weak self] in self?.layoutIfNeeded() }

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        // Одиночный тап (панели) — только если это не двойной; сдвиг ленты — не тап.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(tap)
        // Долгое нажатие на реплику перевода — оригинал и перевод (ADR-091).
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed))
        scroll.addGestureRecognizer(press)
        self.scroll = scroll
        return scroll
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let hit = translationHit(gesture.location(in: canvas)) else { return }
        content?.translation?.inspect(at: hit.point, page: hit.page)
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        guard let scroll else { return }
        let point = gesture.location(in: scroll)
        let anchor = CGPoint(x: point.x - scroll.contentOffset.x, y: point.y - scroll.contentOffset.y)
        zoom(to: StripZoom.toggled(zoom), anchor: anchor)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        // Тап по реплике перевода — оригинал ↔ перевод, мимо — панели.
        if let hit = translationHit(gesture.location(in: canvas)), content?.translation?.tap(at: hit.point, page: hit.page) == true {
            return
        }
        content?.onTap()
    }
    #else
    func makeView() -> NSView {
        let scroll = StripNSScrollView()
        scroll.drawsBackground = true
        scroll.backgroundColor = .black
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = StripZoom.maxZoom
        scroll.documentView = canvas
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.onTile = { [weak self] in self?.layoutIfNeeded() }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didScroll() }
            },
            center.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification, object: scroll, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.commitZoom() }
            },
        ]
        // Двойной клик — как двойной тап; щипок трекпадом и «умное» увеличение
        // двумя пальцами — сам `NSScrollView`.
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(doubleClicked))
        doubleClick.numberOfClicksRequired = 2
        scroll.addGestureRecognizer(doubleClick)
        // Реплики перевода (ADR-091): правый клик — оригинал ↔ перевод, нажать и
        // подержать — оригинал и перевод листом. Одиночный клик не занимаем: он
        // пришёл бы и перед двойным.
        let rightClick = NSClickGestureRecognizer(target: self, action: #selector(rightClicked))
        rightClick.buttonMask = 0x2
        scroll.addGestureRecognizer(rightClick)
        let press = NSPressGestureRecognizer(target: self, action: #selector(pressed))
        scroll.addGestureRecognizer(press)
        self.scroll = scroll
        return scroll
    }

    @objc private func rightClicked(_ gesture: NSClickGestureRecognizer) {
        guard let hit = translationHit(gesture.location(in: canvas)) else { return }
        content?.translation?.tap(at: hit.point, page: hit.page)
    }

    @objc private func pressed(_ gesture: NSPressGestureRecognizer) {
        guard gesture.state == .began, let hit = translationHit(gesture.location(in: canvas)) else { return }
        content?.translation?.inspect(at: hit.point, page: hit.page)
    }

    @objc private func doubleClicked(_ gesture: NSClickGestureRecognizer) {
        guard let scroll else { return }
        let point = gesture.location(in: scroll.contentView)
        let bounds = scroll.contentView.bounds
        let anchor = CGPoint(x: (point.x - bounds.minX) * zoom, y: (point.y - bounds.minY) * zoom)
        zoom(to: StripZoom.toggled(zoom), anchor: anchor)
    }
    #endif

    /// Страница под точкой холста и точка в долях страницы — для реплик перевода.
    private func translationHit(_ point: CGPoint) -> (page: Int, point: CGPoint)? {
        guard content?.translation?.isEnabled == true,
              let tile = tiles.values.first(where: { $0.frame.contains(point) }), tile.frame.width > 0, tile.frame.height > 0
        else { return nil }
        return (tile.page, CGPoint(x: (point.x - tile.frame.minX) / tile.frame.width,
                                   y: (point.y - tile.frame.minY) / tile.frame.height))
    }

    // MARK: - Геометрия прокрутки

    /// Видимая область в точках экрана (без приближения).
    private var viewport: CGSize {
        #if os(iOS)
        scroll?.bounds.size ?? .zero
        #else
        scroll?.contentView.frame.size ?? .zero
        #endif
    }

    private var zoom: CGFloat {
        #if os(iOS)
        scroll?.zoomScale ?? 1
        #else
        scroll?.magnification ?? 1
        #endif
    }

    /// Левый верхний угол экрана в координатах ленты (без приближения).
    private var origin: CGPoint {
        #if os(iOS)
        guard let scroll else { return .zero }
        return CGPoint(x: scroll.contentOffset.x / scroll.zoomScale, y: scroll.contentOffset.y / scroll.zoomScale)
        #else
        scroll?.contentView.bounds.origin ?? .zero
        #endif
    }

    /// Показать ленту с точки `point` (координаты ленты) в левом верхнем углу экрана.
    private func setOrigin(_ point: CGPoint) {
        guard let scroll, let layout else { return }
        let visible = CGSize(width: viewport.width / zoom, height: viewport.height / zoom)
        let x = min(max(point.x, 0), max(layout.width - visible.width, 0))
        let y = min(max(point.y, 0), max(layout.height - visible.height, 0))
        #if os(iOS)
        scroll.contentOffset = StripZoom.contentOffset(showing: CGRect(origin: CGPoint(x: x, y: y), size: visible), zoom: zoom)
        #else
        scroll.contentView.scroll(to: NSPoint(x: x, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        #endif
    }

    /// Размер холста под раскладку (у iOS — с учётом текущего приближения).
    private func applyCanvasSize() {
        guard let layout else { return }
        #if os(iOS)
        guard let scroll else { return }
        let zoom = scroll.zoomScale
        canvas.bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
        canvas.center = CGPoint(x: layout.width * zoom / 2, y: layout.height * zoom / 2)
        scroll.contentSize = CGSize(width: layout.width * zoom, height: layout.height * zoom)
        #else
        canvas.setFrameSize(NSSize(width: layout.width, height: layout.height))
        #endif
    }

    private func setZoomImmediately(_ value: CGFloat) {
        #if os(iOS)
        scroll?.setZoomScale(value, animated: false)
        #else
        scroll?.magnification = value
        #endif
    }

    // MARK: - Содержимое и раскладка

    func update(_ new: StripContent) {
        let old = content
        content = new
        if let old, old.key != new.key || old.count != new.count {
            // Другая книга в том же месте (следующая глава) — всё заново.
            removeAllTiles()
            discovered = [:]
            layout = nil
            restored = false
            reported = nil
            latest = nil
        } else if let old, old.sizes != new.sizes, let current = layout {
            relayout(width: current.width)
        }
        if let old, old.enhance != new.enhance {
            for tile in tiles.values { refreshDetail(tile) }
        }
        if old?.translation !== new.translation {
            for tile in tiles.values { tile.attach(new.translation) }
        }
        layoutIfNeeded()
    }

    private func size(_ page: Int) -> CGSize? {
        guard let content else { return nil }
        return discovered[page] ?? (content.sizes.indices.contains(page) ? content.sizes[page] : nil)
    }

    /// Ширина экрана изменилась (первый показ, поворот, окно Mac) — разложить заново и
    /// остаться на том же месте; приближение — заново 1×: старое к новой ширине не подходит.
    func layoutIfNeeded() {
        let width = viewport.width
        guard content != nil, width > 0, viewport.height > 0, layout?.width != width else { return }
        relayout(width: width)
    }

    private func relayout(width: CGFloat) {
        guard let content else { return }
        let keep = pendingJump ?? (restored ? currentLocation() : nil) ?? content.start
        pendingJump = nil
        quiet += 1
        defer { quiet -= 1 }
        removeAllTiles()
        setZoomImmediately(1)
        detail = 1
        layout = StripLayout(sizes: (0..<content.count).map(size), width: width)
        applyCanvasSize()
        if let layout { setOrigin(CGPoint(x: 0, y: layout.top(of: keep))) }
        if !restored {
            restored = true
            reported = keep
        }
        latest = keep
        updateTiles()
    }

    private func currentLocation() -> StripLocation? {
        layout?.location(top: origin.y)
    }

    /// Размер страницы стал известен: раскладка ниже неё сдвигается, а то, что на
    /// экране, остаётся на месте.
    private func discover(_ pixelSize: CGSize, page: Int) {
        guard discovered[page] == nil, var layout else { return }
        discovered[page] = pixelSize
        let keep = currentLocation()
        layout.setSize(pixelSize, of: page)
        self.layout = layout
        quiet += 1
        defer { quiet -= 1 }
        applyCanvasSize()
        for tile in tiles.values { tile.frame = layout.frame(of: tile.page) }
        // Сдвиг касается экрана, только если страница выше верхнего края или под ним.
        if let keep, page <= keep.page { setOrigin(CGPoint(x: origin.x, y: layout.top(of: keep))) }
        updateTiles()
    }

    // MARK: - Прокрутка и место

    func didScroll() {
        updateTiles()
        report()
    }

    private func report() {
        guard restored, quiet == 0, let location = currentLocation() else { return }
        latest = location
        if let reported, reported.page == location.page, abs(reported.fraction - location.fraction) < 0.05 { return }
        reported = location
        content?.onLocation(location)
    }

    /// Лента уходит с экрана — отдать точное место.
    func flush() {
        if let location = currentLocation(), restored { latest = location }
        if let latest, latest != reported {
            reported = latest
            content?.onLocation(latest)
        }
    }

    /// Перейти к месту (ползунок, оглавление, клавиши) — при любом приближении.
    func scroll(to location: StripLocation) {
        guard let layout else {
            pendingJump = location
            return
        }
        setOrigin(CGPoint(x: origin.x, y: layout.top(of: location)))
        report()
    }

    // MARK: - Приближение

    func perform(_ command: StripZoomCommand) {
        let target: CGFloat = switch command {
        case .zoomIn: StripZoom.stepped(zoom, in: true)
        case .zoomOut: StripZoom.stepped(zoom, in: false)
        case .reset: 1
        }
        zoom(to: target, anchor: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }

    /// Приблизить так, чтобы точка ленты под `anchor` (точка экрана) осталась под ним.
    private func zoom(to target: CGFloat, anchor: CGPoint) {
        guard let scroll, let layout, viewport.width > 0 else { return }
        let current = zoom
        let point = CGPoint(x: origin.x + anchor.x / current, y: origin.y + anchor.y / current)
        let rect = StripZoom.visibleRect(keeping: point, at: anchor, zoom: target, viewport: viewport,
                                         content: CGSize(width: layout.width, height: layout.height))
        #if os(iOS)
        // Прямоугольник той же пропорции, что экран: `zoom(to:)` даст ровно `target`.
        scroll.zoom(to: rect, animated: true)
        #else
        scroll.magnification = target
        setOrigin(rect.origin)
        commitZoom()
        #endif
    }

    /// Щипок или переход закончился — раскодировать видимые страницы под новое приближение.
    func commitZoom() {
        let next = StripZoom.detail(for: zoom)
        guard next != detail else { return }
        detail = next
        updateTiles()
    }

    // MARK: - Страницы у экрана

    private func updateTiles() {
        guard let layout, viewport.height > 0 else { return }
        let top = origin.y
        let visibleHeight = viewport.height / zoom
        let visible = layout.pages(in: top...(top + visibleHeight))
        // Экран сверху и снизу — заранее, чтобы прокрутка не упиралась в пустые страницы.
        let margin = viewport.height
        guard let near = layout.pages(in: (top - margin)...(top + visibleHeight + margin)) else {
            removeAllTiles()
            return
        }
        for (page, tile) in tiles where !near.contains(page) {
            tile.release()
            tile.removeFromSuperview()
            tiles[page] = nil
        }
        for page in near {
            let tile: StripTileView
            if let existing = tiles[page] {
                tile = existing
            } else {
                tile = StripTileView(page: page)
                tile.frame = layout.frame(of: page)
                tile.attach(content?.translation)
                canvas.addSubview(tile)
                tiles[page] = tile
                loadBase(tile)
            }
            // Подробнее — только то, что на экране: приближенная страница в разы тяжелее.
            let wanted = visible?.contains(page) == true ? detail : 1
            if tile.detail != wanted {
                tile.detail = wanted
                refreshDetail(tile)
            } else if tile.isNew {
                refreshDetail(tile)
            }
            tile.isNew = false
        }
    }

    private func removeAllTiles() {
        for tile in tiles.values {
            tile.release()
            tile.removeFromSuperview()
        }
        tiles = [:]
    }

    /// Ширина ленты в пикселях.
    private var stripPixels: CGFloat {
        (layout?.width ?? 0) * (content?.displayScale ?? 1)
    }

    /// Страница под ширину ленты — как без приближения; в общем кэше раскодированных.
    private func loadBase(_ tile: StripTileView) {
        guard let content else { return }
        let page = tile.page
        let load = content.load
        let width = stripPixels
        let knownSize = size(page)
        let memoryKey = "\(content.key)/\(page)@w\(Int(width))"
        if let known = ComicImageMemory.shared.image(memoryKey) {
            tile.base = known
            return
        }
        tile.baseTask = Task { [weak self, weak tile] in
            let result = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGSize)? in
                guard let data = await load(page), let size = ComicImageIO.pixelSize(data) ?? knownSize else { return nil }
                let decodeWidth = StripZoom.decodeWidth(pixelSize: size, stripWidth: width, detail: 1)
                return ComicImageIO.decode(data, maxSide: StripZoom.decodeSide(pixelSize: size, width: decodeWidth)).map { ($0, size) }
            }.value
            guard !Task.isCancelled, let (image, size) = result else { return }
            ComicImageMemory.shared.store(image, memoryKey)
            tile?.base = image
            if knownSize == nil { self?.discover(size, page: page) }
        }
    }

    /// Подробная картинка (приближение) и улучшенная (слабый скан) под ступень страницы.
    private func refreshDetail(_ tile: StripTileView) {
        guard let content else { return }
        tile.detailTask?.cancel()
        let detail = tile.detail
        if detail <= 1 { tile.detailed = nil }
        guard content.enhance || detail > 1 else {
            tile.enhanced = nil
            return
        }
        let page = tile.page
        let load = content.load
        let enhance = content.enhance
        let width = stripPixels
        let memoryKey = "\(content.key)/\(page)@w\(Int(width))x\(Int(detail))"
        tile.detailTask = Task { [weak tile] in
            guard let data = await load(page), !Task.isCancelled, let size = ComicImageIO.pixelSize(data) else { return }
            if detail > 1 {
                var image = ComicImageMemory.shared.image(memoryKey)
                if image == nil {
                    image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                        let base = StripZoom.decodeWidth(pixelSize: size, stripWidth: width, detail: 1)
                        let wanted = StripZoom.decodeWidth(pixelSize: size, stripWidth: width, detail: detail)
                        // Страница и так не крупнее ленты — подробнее не будет.
                        guard wanted > base + 1 else { return nil }
                        return ComicImageIO.decode(data, maxSide: StripZoom.decodeSide(pixelSize: size, width: wanted))
                    }.value
                    if let image { ComicImageMemory.shared.store(image, memoryKey) }
                }
                guard !Task.isCancelled else { return }
                tile?.detailed = image
            }
            guard enhance else {
                tile?.enhanced = nil
                return
            }
            let viewport = StripZoom.enhanceViewport(pixelSize: size, stripWidth: width, detail: detail)
            let result = await EnhancedPageCache.shared.image(data: data, viewport: viewport)
            if !Task.isCancelled { tile?.enhanced = result }
        }
    }

    deinit {
        #if os(macOS)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        #endif
    }
}

#if os(iOS)
extension StripController: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { didScroll() }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { didScroll() }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) { commitZoom() }
}

final class StripUIScrollView: UIScrollView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
#else
final class StripNSScrollView: NSScrollView {
    var onTile: (() -> Void)?

    override func tile() {
        super.tile()
        onTile?()
    }
}

/// Холст ленты: сверху вниз, как на iOS.
final class StripCanvas: NSView {
    override var isFlipped: Bool { true }
}
#endif

/// Страница ленты: картинка во всю рамку; пока её нет — индикатор. Картинок три: под
/// ширину ленты, подробная (приближение) и улучшенная — показывается самая крупная.
@MainActor
final class StripTileView: StripPlatformView {
    let page: Int
    /// Ступень подробности, под которую страница раскодирована (или раскодируется).
    var detail: CGFloat = 1
    /// Только что создана: подробную и улучшенную ещё не просили.
    var isNew = true
    var baseTask: Task<Void, Never>?
    var detailTask: Task<Void, Never>?
    var base: CGImage? { didSet { show() } }
    var detailed: CGImage? { didSet { show() } }
    var enhanced: CGImage? { didSet { show() } }

    /// Реплики перевода поверх страницы (ADR-091).
    private var translation: ComicTranslationOverlayView?

    #if os(iOS)
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    #else
    private let imageView = NSImageView()
    private let spinner = NSProgressIndicator()
    #endif

    init(page: Int) {
        self.page = page
        super.init(frame: .zero)
        #if os(iOS)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        imageView.contentMode = .scaleAspectFill
        spinner.color = .white
        spinner.startAnimating()
        #else
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageView.imageScaling = .scaleAxesIndependently
        imageView.isEditable = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.startAnimation(nil)
        #endif
        addSubview(imageView)
        addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    #if os(iOS)
    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }
    #else
    override func layout() {
        super.layout()
        place()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #endif

    /// Слой перевода: есть контроллер — есть слой (пустой, пока перевод выключен).
    func attach(_ controller: ComicTranslationController?) {
        translation?.removeFromSuperview()
        translation = nil
        guard let controller else { return }
        let overlay = ComicTranslationOverlayView(controller: controller, page: page)
        overlay.frame = bounds
        addSubview(overlay)
        translation = overlay
    }

    private func place() {
        imageView.frame = bounds
        translation?.frame = bounds
        let side: CGFloat = 24
        spinner.frame = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
    }

    private func show() {
        let image = [enhanced, detailed, base].compactMap { $0 }.max { $0.width < $1.width }
        #if os(iOS)
        imageView.image = image.map { UIImage(cgImage: $0) }
        spinner.isHidden = image != nil
        #else
        imageView.image = image.map { NSImage(cgImage: $0, size: .zero) }
        spinner.isHidden = image != nil
        #endif
    }

    /// Ушла от экрана — картинки отпускаем (в общем кэше они ещё полежат).
    func release() {
        baseTask?.cancel()
        detailTask?.cancel()
        base = nil
        detailed = nil
        enhanced = nil
    }
}
