#if os(macOS)
import AppKit
import Foundation
import MBookDomain
@testable import MBookMacUI
@testable import MBookTypeset
import Testing

/// Страница Mac рисуется без окна: так проверяется, что вёрстка CoreText
/// одинаково ложится в NSView и что клики находят сноски и зоны листания.
@Suite("Mac: страница")
@MainActor
struct MacPageTests {
    static func content(theme: ReaderTheme = .light) -> MacPageView.Content {
        let children: [DocumentNode] = (0..<30).map { index in
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Абзац \(index): довольно длинная строка текста, чтобы страница заполнилась."),
                .inline(.footnote(id: "n\(index)"), children: [.text("\(index)")]),
            ])
        }
        let column = CGSize(width: 340, height: 520)
        let chapter = AttributedBuilder(settings: ReaderSettings(theme: theme)).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children),
            spineIndex: 0, columnWidth: column.width, columnHeight: column.height, bookLanguage: "ru"
        ))
        let pages = Paginator().paginate(chapter, columnSize: column)
        return MacPageView.Content(
            chapter: chapter, pages: Array(pages.prefix(2)), images: [:], theme: theme,
            insets: NSEdgeInsets(top: 40, left: 30, bottom: 40, right: 30), gutter: 60, columns: 2, highlights: []
        )
    }

    static func render(_ view: NSView) -> NSBitmapImageRep {
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    @Test("Разворот рисуется: в обеих колонках есть текст, фон — цвета темы")
    func draws() throws {
        let view = MacPageView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.content = Self.content()
        let bitmap = Self.render(view)
        func darkPixels(inColumnFrom x0: Int, to x1: Int) -> Int {
            var count = 0
            for x in stride(from: x0, to: x1, by: 3) {
                for y in stride(from: 60, to: 540, by: 3) {
                    if let color = bitmap.colorAt(x: x, y: y), color.brightnessComponent < 0.4 { count += 1 }
                }
            }
            return count
        }
        #expect(darkPixels(inColumnFrom: 40, to: 360) > 200, "в левой колонке нет текста")
        #expect(darkPixels(inColumnFrom: 440, to: 760) > 200, "в правой колонке нет текста")
        let corner = try #require(bitmap.colorAt(x: 2, y: 2))
        #expect(corner.brightnessComponent > 0.95, "фон светлой темы должен быть белым")

        view.content = Self.content(theme: .black)
        let dark = Self.render(view)
        #expect((dark.colorAt(x: 2, y: 2)?.brightnessComponent ?? 1) < 0.05, "фон чёрной темы")
    }

    @Test("Клик по маркеру сноски — сноска, по краю — листание")
    func clicks() throws {
        let view = MacPageView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let content = Self.content()
        view.content = content
        _ = Self.render(view)  // раскладки строятся при отрисовке

        // Первая сноска левой колонки — в координатах окна.
        let layout = PageLayout(page: content.pages[0], chapter: content.chapter, columnSize: view.columnSize)
        let mark = try #require(layout.footnotes(in: content.chapter).first)
        let point = CGPoint(x: mark.rect.midX + content.insets.left, y: mark.rect.midY + content.insets.bottom)
        var received: MacPageView.Click?
        view.onClick = { received = $0 }
        view.simulateClick(at: point)
        guard case .footnote(let hit, _)? = received else {
            Issue.record("ожидали сноску, получили \(String(describing: received))")
            return
        }
        #expect(hit.id == mark.id)

        view.simulateClick(at: CGPoint(x: 790, y: 5))
        if case .turn(let forward)? = received { #expect(forward) } else { Issue.record("правый край должен листать вперёд") }
        view.simulateClick(at: CGPoint(x: 5, y: 5))
        if case .turn(let forward)? = received { #expect(!forward) } else { Issue.record("левый край должен листать назад") }
    }

    @Test("Выделение мышью: позиции из обеих колонок, край — видимая часть, прямоугольник под текстом")
    func selection() throws {
        let view = MacPageView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let content = Self.content()
        view.content = content
        let visible = try #require(view.visibleRange)

        // Точка в правой колонке даёт позицию дальше, чем в левой: разворот — один кусок главы.
        let left = try #require(view.stringIndex(at: CGPoint(x: 100, y: 500)))
        let right = try #require(view.stringIndex(at: CGPoint(x: 500, y: 500)))
        #expect(right > left)
        #expect(right >= content.pages[1].range.location)

        view.setSelection(NSRange(location: left, length: right - left))
        let selected = try #require(view.selection)
        #expect(selected.length > 0)
        #expect(NSMaxRange(selected) <= NSMaxRange(visible))
        let rect = view.selectionRect(selected)
        #expect(rect.minX < 400 && rect.maxX > 400, "выделение через разворот должно занимать обе колонки")

        // Выделение за пределами видимого обрезается.
        view.setSelection(NSRange(location: visible.location, length: visible.length + 500))
        #expect(view.selection.map(NSMaxRange) == NSMaxRange(visible))

        // Новая страница снимает выделение.
        view.content = MacPageView.Content(
            chapter: content.chapter, pages: [content.pages[1]], images: [:], theme: .light,
            insets: content.insets, gutter: 0, columns: 1, highlights: []
        )
        #expect(view.selection == nil)
    }

    @Test("Клик по цитате открывает цитату, а не листает")
    func quoteClick() throws {
        let view = MacPageView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let base = Self.content()
        let quote = NSRange(location: base.pages[0].range.location + 20, length: 60)
        view.content = MacPageView.Content(
            chapter: base.chapter, pages: base.pages, images: [:], theme: .light,
            insets: base.insets, gutter: base.gutter, columns: 2, highlights: [], quotes: [quote]
        )
        let layout = PageLayout(page: base.pages[0], chapter: base.chapter, columnSize: view.columnSize)
        let line = try #require(layout.rects(for: quote).first)
        var received: MacPageView.Click?
        view.onClick = { received = $0 }
        view.simulateClick(at: CGPoint(x: line.midX + base.insets.left, y: line.midY + base.insets.bottom))
        guard case .quote(let range, _)? = received else {
            Issue.record("ожидали цитату, получили \(String(describing: received))")
            return
        }
        #expect(range == quote)
    }
}
#endif

#if os(macOS)
import MBookLibrary
import MBookReader
import SwiftUI

@Suite("Mac: окно книги")
@MainActor
struct MacReaderWindowTests {
    @Test("Книга из корпуса открывается в окне читалки и рисует текст")
    func opensBook() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mac-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let record) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("книга не импортировалась")
            return
        }
        let settings = ReaderSettingsStore()
        let host = NSHostingView(rootView: MacBookWindow(bookID: record.id, store: store, settingsStore: settings))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        // Книга грузится и верстается асинхронно — ждём, пока появится страница.
        var page: MacPageView?
        for _ in 0..<100 where page?.content == nil {
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            page = Self.find(MacPageView.self, in: host)
        }
        let view = try #require(page, "страница не появилась")
        #expect(view.content != nil, "страница без содержимого")
        #expect(view.content?.chapter.plainText(in: NSRange(location: 0, length: 40)).contains("Глава 1") == true)
    }

    static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews { if let match = find(type, in: subview) { return match } }
        return nil
    }
}
#endif
