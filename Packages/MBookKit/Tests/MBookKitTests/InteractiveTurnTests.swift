#if canImport(UIKit)
import Foundation
import MBookDomain
import MBookFormatFB2
import MBookLibrary
import MBookReader
import MBookTypeset
@testable import MBookUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Листание за пальцем на уровне контроллера (ADR-017): жест подаётся сценарием,
/// а проверяется то, что видно на экране. Только iOS — на macOS нет UIKit, и
/// `make test` его пропускает. Весь тестовый таргет под iOS не собирается
/// (AppKit в тестах Mac), поэтому запускать отдельным пакетом с этим файлом:
/// `xcodebuild test -scheme <Пакет>-Package -destination 'platform=iOS Simulator,…'`.
@Suite("Листание за пальцем", .serialized)
@MainActor
struct InteractiveTurnTests {
    /// Жест с заданным смещением, скоростью и состоянием — без настоящих касаний.
    final class ScriptedPan: UIPanGestureRecognizer {
        var x: CGFloat = 0
        var speed: CGFloat = 0
        var scripted: UIGestureRecognizer.State = .possible

        override var state: UIGestureRecognizer.State {
            get { scripted }
            set { scripted = newValue }
        }

        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 0) }
        override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: speed, y: 0) }
    }

    struct Reader {
        let window: UIWindow
        let controller: ReaderPageController
        let model: ReaderViewModel
        let root: URL
    }

    static func book() throws -> FB2Document {
        let sections = (0..<2).map { index in
            let paragraphs = (0..<40).map {
                "<p>Chapter \(index), paragraph \($0). The rain had not stopped for a week. Nobody knew where the fishing boats had gone.</p>"
            }
            return "<section id=\"s\(index)\"><title><p>Chapter \(index)</p></title>\(paragraphs.joined())</section>"
        }.joined()
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Turns</book-title><lang>en</lang></title-info></description>
        <body>\(sections)</body></FictionBook>
        """
        return try FB2Document(data: Data(fb2.utf8))
    }

    static func open(transition: PageTransition, size: CGSize, duration: Double = 0.05) async throws -> Reader {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("turns-\(UUID().uuidString)")
        let record = BookRecord(title: "Turns", authors: [], language: "en", format: .fb2, fileName: "turns.fb2",
                                fileSize: 0, contentHash: "turns-\(UUID().uuidString)", hasCover: false,
                                locator: ReadingLocator(spineIndex: 0, characterOffset: 0))
        var settings = ReaderSettings()
        settings.transition = transition
        settings.swipeToTurn = true
        settings.transitionDuration = duration
        let model = ReaderViewModel(record: record, document: try book(), store: LibraryStore(root: root), settings: settings)
        let controller = ReaderPageController(model: model)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        try await wait { controller.front.content != nil && controller.neighbours[true] != nil }
        return Reader(window: window, controller: controller, model: model, root: root)
    }

    static func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    /// Дождаться, пока лист встанет на место и соседи будут готовы.
    static func settle(_ reader: Reader) async throws {
        let controller = reader.controller
        try await wait { !controller.isTurning && controller.interactive == nil }
        // Хост на SwiftUI перерисовывает страницу на каждое изменение модели.
        controller.refresh()
        try await wait {
            controller.neighbours[true] != nil && (reader.model.spreadStart == 0 || controller.neighbours[false] != nil)
        }
    }

    /// Сколько тёмных точек (текста) на снимке экрана — так, как его сложил UIKit.
    static func inkedPixels(_ view: UIView) -> Int {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        let step = cg.bitsPerPixel / 8
        var count = 0
        for y in stride(from: 0, to: cg.height, by: 2) {
            for x in stride(from: 0, to: cg.width, by: 2) {
                let offset = y * cg.bytesPerRow + x * step
                if Int(bytes[offset]) + Int(bytes[offset + 1]) + Int(bytes[offset + 2]) < 300 { count += 1 }
            }
        }
        return count
    }

    /// Жест: потянуть на `distance` и отпустить со скоростью `speed`.
    static func drag(_ controller: ReaderPageController, distance: CGFloat, speed: CGFloat) {
        let pan = ScriptedPan(target: nil, action: nil)
        pan.scripted = .began
        controller.handlePagePan(pan)
        for step in 1...4 {
            pan.scripted = .changed
            pan.x = distance * CGFloat(step) / 4
            controller.handlePagePan(pan)
        }
        pan.scripted = .ended
        pan.speed = speed
        controller.handlePagePan(pan)
    }

    enum Follow: CaseIterable { case tap, swipe }

    @Test(
        "После отменённого жеста следующая страница видна целиком — во всех режимах, вперёд и назад",
        arguments: [PageTransition.slide, .cover, .fade, .none], [true, false]
    )
    func cancelledTurnThenTurn(transition: PageTransition, forward: Bool) async throws {
        for size in [CGSize(width: 390, height: 844), CGSize(width: 1180, height: 820)] {
            for follow in Follow.allCases {
                let reader = try await Self.open(transition: transition, size: size)
                defer {
                    reader.model.close()
                    try? FileManager.default.removeItem(at: reader.root)
                }
                let controller = reader.controller
                let width = size.width
                if !forward {
                    // Назад есть куда: сначала пара страниц вперёд.
                    controller.turn(forward: true)
                    try await Self.settle(reader)
                    controller.turn(forward: true)
                    try await Self.settle(reader)
                }
                let sign: CGFloat = forward ? -1 : 1
                let before = reader.model.spreadStart

                // Потянули на десятую часть и передумали: лист вернулся.
                Self.drag(controller, distance: sign * width * 0.1, speed: 0)
                try await Self.settle(reader)
                #expect(reader.model.spreadStart == before)
                #expect(controller.front.frame == controller.view.bounds, "\(transition) \(size) \(follow)")
                #expect(controller.back.isHidden)

                // Теперь листаем по-настоящему.
                switch follow {
                case .tap: controller.turn(forward: forward)
                case .swipe: Self.drag(controller, distance: sign * width * 0.6, speed: sign * 800)
                }
                try await Self.settle(reader)
                #expect(reader.model.spreadStart != before, "\(transition) \(size) \(follow)")
                #expect(controller.front.frame == controller.view.bounds, "\(transition) \(size) \(follow)")
                #expect(!controller.front.isHidden)
                #expect(controller.front.content?.pages.first?.range.location == reader.model.currentPage?.range.location)
                #expect(Self.inkedPixels(controller.view) > 500, "страница пустая: \(transition) \(size) \(follow)")
            }
        }
    }
    @Test(
        "Пока лист перелистывается тапом, перерисовка не подменяет уходящую страницу",
        arguments: [PageTransition.slide, .cover, .fade], [true, false]
    )
    func refreshDuringTapTurn(transition: PageTransition, forward: Bool) async throws {
        let reader = try await Self.open(transition: transition, size: CGSize(width: 390, height: 844), duration: 0.6)
        defer {
            reader.model.close()
            try? FileManager.default.removeItem(at: reader.root)
        }
        let controller = reader.controller
        if !forward {
            reader.model.settings.transitionDuration = 0.05
            controller.turn(forward: true)
            try await Self.settle(reader)
            reader.model.settings.transitionDuration = 0.6
        }
        let outgoing = try #require(controller.front.content?.pages.first?.range.location)
        let before = reader.model.spreadStart
        controller.turn(forward: forward)
        // Модель сдвинулась до анимации — SwiftUI тут же зовёт перерисовку.
        try await Self.wait { reader.model.spreadStart != before }
        controller.refresh()
        #expect(controller.isTurning, "лист уже докрутился — проверка ничего не значит")
        #expect(controller.front.content?.pages.first?.range.location == outgoing, "\(transition) \(forward)")

        // После анимации на экране новая страница и соседи от неё — без помощи хоста.
        try await Self.wait { !controller.isTurning }
        try await Self.wait { controller.neighbours[!forward]?.pages.first?.range.location == outgoing }
        #expect(controller.front.content?.pages.first?.range.location == reader.model.currentPage?.range.location)
        #expect(controller.front.frame == controller.view.bounds)
        #expect(Self.inkedPixels(controller.view) > 500)
    }
}
#endif
