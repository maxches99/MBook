#if os(macOS)
import AppKit
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookReader
import SwiftUI

/// Комикс на Mac: картинка на всё окно, в широком окне — разворот, широкая
/// картинка — одна. Манга листается зеркально: ←, клик слева — вперёд, а первая
/// страница разворота — правая.
public struct MacComicView: View {
    let record: BookRecord
    let document: ComicDocument
    let store: LibraryStore
    @State private var page: Int
    @State private var rightToLeft: Bool
    /// Размер области страниц — от него зависит, есть ли разворот.
    @State private var size: CGSize = .zero
    @FocusState private var focused: Bool

    public init(record: BookRecord, document: ComicDocument, store: LibraryStore) {
        self.record = record
        self.document = document
        self.store = store
        _page = State(initialValue: min(max(record.locator?.spineIndex ?? 0, 0), max(document.spine.count - 1, 0)))
        _rightToLeft = State(initialValue: record.rightToLeft ?? (document.pageProgression == .rightToLeft))
    }

    private func screens(for size: CGSize) -> [[Int]] {
        PageSpreads.screens(sizes: document.pageSizes, spread: PageSpreads.wantsSpread(in: size))
    }

    public var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let screens = screens(for: geometry.size)
                pages(screens[PageSpreads.screen(containing: page, in: screens)])
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .local) { location in
                        // Края окна листают, как в читалке; у манги — зеркально.
                        if location.x < geometry.size.width * 0.25 { turn(forward: rightToLeft) }
                        if location.x > geometry.size.width * 0.75 { turn(forward: !rightToLeft) }
                    }
                    .onAppear { size = geometry.size }
                    .onChange(of: geometry.size) { _, new in size = new }
            }
            .background(Color.black)
            HStack {
                Button { turn(forward: rightToLeft) } label: { Image(systemName: "chevron.left") }
                    .disabled(target(forward: rightToLeft) == nil)
                Text("\(page + 1) из \(document.spine.count)").monospacedDigit()
                Button { turn(forward: !rightToLeft) } label: { Image(systemName: "chevron.right") }
                    .disabled(target(forward: !rightToLeft) == nil)
                Spacer()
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
        .onChange(of: rightToLeft) { _, new in
            let store = store
            let id = record.id
            Task { await store.setRightToLeft(bookID: id, new) }
        }
        .navigationTitle(record.title)
    }

    /// Страницы экрана рядом, одной высоты; у манги первая — справа.
    private func pages(_ screen: [Int]) -> some View {
        HStack(spacing: 0) {
            ForEach(rightToLeft ? screen.reversed() : screen, id: \.self) { index in
                if let data = document.image(at: index), let image = NSImage(data: data) {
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
        guard let target = target(forward: forward) else { return }
        page = target
        var locator = ReadingLocator(spineIndex: target, characterOffset: 0)
        locator.progression = document.spine.count > 1 ? Double(target) / Double(document.spine.count - 1) : 1
        let store = store
        let id = record.id
        Task { await store.updateProgress(bookID: id, locator: locator) }
    }
}
#endif
