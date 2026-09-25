import MBookDomain
import MBookLibrary
import PDFKit
import SwiftUI

/// Просмотрщик PDF на PDFKit: листание, масштаб, поиск и выделение — системные.
/// Место чтения — номер страницы, как глава у остальных книг.
@MainActor
@Observable
public final class PDFReaderModel {
    public let record: BookRecord
    public let document: PDFDocument?
    public private(set) var pageIndex = 0
    private let store: LibraryStore
    private var saveTask: Task<Void, Never>?

    public init(record: BookRecord, data: Data?, store: LibraryStore) {
        self.record = record
        self.store = store
        document = data.flatMap(PDFDocument.init(data:))
        pageIndex = record.locator?.spineIndex ?? 0
    }

    public var pageCount: Int { document?.pageCount ?? 0 }

    public func pageChanged(to index: Int) {
        guard index != pageIndex else { return }
        pageIndex = index
        let count = max(pageCount, 1)
        let locator = ReadingLocator(spineIndex: index, characterOffset: 0, progression: Double(index + 1) / Double(count))
        saveTask?.cancel()
        let store = store
        let id = record.id
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await store.updateProgress(bookID: id, locator: locator)
        }
    }

    public func open() async {
        await store.markOpened(bookID: record.id)
    }
}

#if os(iOS)
typealias PlatformViewRepresentable = UIViewRepresentable
#else
typealias PlatformViewRepresentable = NSViewRepresentable
#endif

struct PDFKitView: PlatformViewRepresentable {
    let model: PDFReaderModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    #if os(iOS)
    func makeUIView(context: Context) -> PDFView { make(context) }
    func updateUIView(_ view: PDFView, context: Context) {}
    #else
    func makeNSView(context: Context) -> PDFView { make(context) }
    func updateNSView(_ view: PDFView, context: Context) {}
    #endif

    private func make(_ context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = model.document
        if let page = model.document?.page(at: model.pageIndex) { view.go(to: page) }
        context.coordinator.observe(view)
        return view
    }

    @MainActor
    final class Coordinator: NSObject {
        let model: PDFReaderModel
        private var observer: (any NSObjectProtocol)?

        init(model: PDFReaderModel) {
            self.model = model
        }

        func observe(_ view: PDFView) {
            observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
                guard let view, let page = view.currentPage, let document = view.document else { return }
                let index = document.index(for: page)
                MainActor.assumeIsolated { self?.model.pageChanged(to: index) }
            }
        }
    }
}

public struct PDFReaderView: View {
    @State private var model: PDFReaderModel
    let onClose: (() -> Void)?

    public init(record: BookRecord, data: Data?, store: LibraryStore, onClose: (() -> Void)? = nil) {
        _model = State(wrappedValue: PDFReaderModel(record: record, data: data, store: store))
        self.onClose = onClose
    }

    public var body: some View {
        Group {
            if model.document != nil {
                PDFKitView(model: model)
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .bottom) {
                        Text("\(model.pageIndex + 1) / \(model.pageCount)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .padding(10)
                    }
            } else {
                ContentUnavailableView("PDF не открывается", systemImage: "doc.richtext")
            }
        }
        .navigationTitle(model.record.title)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть", action: onClose) }
            }
        }
        .task { await model.open() }
    }
}
