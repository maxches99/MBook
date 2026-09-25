import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset
import Observation
import SwiftUI

/// Где в переводе то место, которое читают в оригинале. Если глав столько же —
/// та же глава и та же доля внутри неё; иначе — та же доля всей книги по знакам
/// (переводы растягивают или сжимают текст, но в целом равномерно).
public enum ParallelMapping {
    public static func map(
        spine: Int, fraction: Double, source: [Int], target: [Int]
    ) -> (spine: Int, fraction: Double) {
        guard !target.isEmpty else { return (0, 0) }
        let fraction = min(max(fraction, 0), 1)
        if source.count == target.count { return (min(spine, target.count - 1), fraction) }
        let sourceSizes = source.map { Double(max($0, 1)) }
        let targetSizes = target.map { Double(max($0, 1)) }
        let before = sourceSizes.prefix(spine).reduce(0, +)
        let global = (before + fraction * sourceSizes[min(spine, sourceSizes.count - 1)]) / sourceSizes.reduce(0, +)
        var goal = global * targetSizes.reduce(0, +)
        for (index, size) in targetSizes.enumerated() {
            if goal <= size || index == targetSizes.count - 1 { return (index, min(goal / size, 1)) }
            goal -= size
        }
        return (targetSizes.count - 1, 1)
    }
}

/// Панель второй книги: глава целиком абзацами, нужное место — в середине.
@MainActor
@Observable
public final class ParallelReader {
    public private(set) var title = ""
    public private(set) var chapterTitle = ""
    public private(set) var paragraphs: [String] = []
    public private(set) var focus = 0
    public private(set) var errorMessage: String?
    /// Поправка выравнивания в абзацах: подвинули кнопками ‹ ›.
    public private(set) var nudge = 0

    private let store: LibraryStore
    private let pairedID: UUID
    private var document: (any BookDocument)?
    private var search: BookSearchService?
    private var loadedSpine: Int?
    private var baseFocus = 0

    public init(store: LibraryStore, pairedID: UUID) {
        self.store = store
        self.pairedID = pairedID
    }

    /// Пойти за читателем: глава `spine`, доля `fraction` внутри неё, число
    /// знаков по главам оригинала.
    public func follow(spine: Int, fraction: Double, sourceSizes: [Int]) async {
        do {
            if document == nil {
                guard let record = await store.book(id: pairedID) else {
                    errorMessage = String(localized: "Связанной книги больше нет на полке.")
                    return
                }
                let opened = try await store.open(record)
                document = opened
                search = BookSearchService(document: opened, settings: ReaderSettings())
                title = record.title
            }
            guard let document, let search else { return }
            let target = ParallelMapping.map(spine: spine, fraction: fraction, source: sourceSizes,
                                             target: document.spine.map(\.characterCount))
            if loadedSpine != target.spine {
                let text = await search.chapterText(at: target.spine)
                paragraphs = text.components(separatedBy: CharacterSet(charactersIn: "\n\u{2028}"))
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                loadedSpine = target.spine
                chapterTitle = Self.title(for: target.spine, in: document.toc) ?? String(localized: "Глава \(target.spine + 1)")
                nudge = 0
            }
            // Абзац по доле знаков главы, а не по номеру: абзацы разной длины.
            let lengths = paragraphs.map { max($0.count, 1) }
            var goal = Double(lengths.reduce(0, +)) * target.fraction
            var index = 0
            for (number, length) in lengths.enumerated() {
                index = number
                if goal < Double(length) { break }
                goal -= Double(length)
            }
            baseFocus = index
            focus = clamp(baseFocus + nudge)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func shift(by delta: Int) {
        nudge += delta
        focus = clamp(baseFocus + nudge)
    }

    private func clamp(_ value: Int) -> Int { min(max(value, 0), max(paragraphs.count - 1, 0)) }

    private static func title(for spine: Int, in toc: [TOCEntry]) -> String? {
        for entry in toc {
            if entry.spineIndex == spine { return entry.title }
            if let nested = title(for: spine, in: entry.children) { return nested }
        }
        return nil
    }
}

/// Панель параллельного текста: абзацы, текущий — выделен и в середине.
public struct ParallelPanel: View {
    @Bindable var parallel: ParallelReader

    public init(parallel: ParallelReader) {
        self.parallel = parallel
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(parallel.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(parallel.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { parallel.shift(by: -1) } label: { Image(systemName: "chevron.up") }
                    .accessibilityLabel("Абзац выше")
                Button { parallel.shift(by: 1) } label: { Image(systemName: "chevron.down") }
                    .accessibilityLabel("Абзац ниже")
            }
            .buttonStyle(.borderless)
            .padding(12)
            Divider()
            if let error = parallel.errorMessage {
                ContentUnavailableView("Не открывается", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(parallel.paragraphs.enumerated()), id: \.offset) { index, paragraph in
                                Text(paragraph)
                                    .font(.system(.body, design: .serif))
                                    .foregroundStyle(abs(index - parallel.focus) <= 1 ? Color.primary : Color.secondary)
                                    .padding(6)
                                    .background(index == parallel.focus ? Color.accentColor.opacity(0.12) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .textSelection(.enabled)
                                    .id(index)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: parallel.focus, initial: true) { _, focus in
                        withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(focus, anchor: .center) }
                    }
                    .onChange(of: parallel.paragraphs.count) { proxy.scrollTo(parallel.focus, anchor: .center) }
                }
            }
        }
    }
}

extension ReaderViewModel {
    /// Где читатель сейчас — для параллельной панели: глава, доля в ней и
    /// размеры глав оригинала.
    public var parallelAnchor: (spine: Int, fraction: Double, sizes: [Int])? {
        guard let chapter, let page = currentPage else { return nil }
        let offset = chapter.typeset.plainOffset(for: page.range.location)
        return (position.spineIndex, Double(offset) / Double(max(chapter.typeset.plainLength, 1)), spineSizes)
    }
}
