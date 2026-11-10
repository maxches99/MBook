import MBookLibrary
import MBookOCR
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import VisionKit
#endif

/// Бумажная книга по штрихкоду ISBN (ADR-119): живой сканер на iPhone и iPad, снимок,
/// файл или ввод руками → карточка издания из Open Library или FantLab → на бумажную
/// полку или в «Хочу прочитать». После добавления — сразу следующая: стопку книг
/// удобно сканировать подряд.
struct ISBNScanView: View {
    let store: LibraryStore
    let onAdded: () -> Void

    @State private var typed = ""
    @State private var isbn: String?
    @State private var cards: [PaperCatalog.Card] = []
    @State private var isLooking = false
    @State private var message: String?
    @State private var added: String?
    @State private var presence = ShelfMatch.Presence()
    @State private var photo: PhotosPickerItem?
    @State private var showsScanner = false
    @State private var showsCamera = false
    @State private var showsFileImporter = false
    @State private var draft: PaperBook?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let added {
                    Section { Label(added, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                }
                sourceSection
                if isLooking {
                    Section {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Ищу издание…").foregroundStyle(.secondary)
                        }
                    }
                }
                if let message {
                    Section { Text(message).foregroundStyle(.secondary) }
                }
                ForEach(cards) { card in cardSection(card) }
                if let isbn, !isLooking, cards.isEmpty {
                    Section {
                        Button("Заполнить карточку вручную") { draft = PaperBook(title: "", isbn: isbn) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Штрихкод ISBN")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово") { dismiss() } }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    let data = try? await item.loadTransferable(type: Data.self)
                    photo = nil
                    await read(data)
                }
            }
            .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                let access = url.startAccessingSecurityScopedResource()
                let data = try? Data(contentsOf: url)
                if access { url.stopAccessingSecurityScopedResource() }
                Task { await read(data) }
            }
            #if os(macOS)
            .importsItemProviders([.image]) { providers in
                guard let provider = providers.first else { return false }
                Task { await read(await ShelfScanView.imageData(provider)) }
                return true
            }
            #endif
            #if os(iOS)
            .fullScreenCover(isPresented: $showsScanner) {
                BarcodeScanner { code in
                    showsScanner = false
                    Task { await lookUp(code) }
                } onCancel: {
                    showsScanner = false
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $showsCamera) {
                CameraCapture { image in
                    showsCamera = false
                    Task { await read(image?.jpegData(compressionQuality: 0.9)) }
                }
                .ignoresSafeArea()
            }
            #endif
            .sheet(item: $draft) { book in
                PaperBookEditor(book: book, isNew: true) { edited in
                    Task { await addPaper(edited, title: edited.title) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    private var sourceSection: some View {
        Section {
            #if os(iOS)
            if BarcodeScanner.isAvailable {
                Button { showsScanner = true } label: { Label("Сканировать штрихкод", systemImage: "barcode.viewfinder") }
            } else if CameraCapture.isAvailable {
                Button { showsCamera = true } label: { Label("Снять штрихкод", systemImage: "camera") }
            }
            #endif
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Снимок из «Фото»", systemImage: "photo.on.rectangle")
            }
            Button { showsFileImporter = true } label: { Label("Снимок из файла…", systemImage: "folder") }
            HStack {
                TextField(text: $typed, prompt: Text(verbatim: "978-5-…")) { Text(verbatim: "ISBN") }
                    .autocorrectionDisabled()
                    .numberKeyboard()
                    .onSubmit { Task { await lookUp(typed) } }
                Button("Найти") { Task { await lookUp(typed) } }
                    .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty || isLooking)
            }
        } footer: {
            Text("Штрихкод — на задней обложке, над ним напечатан ISBN. Подойдёт и ISBN со страницы с выходными данными.")
        }
    }

    private func cardSection(_ card: PaperCatalog.Card) -> some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                CandidateCover(url: card.coverURL).frame(width: 60, height: 88)
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.title).font(.headline)
                    Text(card.authorLine).font(.subheadline).foregroundStyle(.secondary)
                    let edition = [card.publisher, card.year.map(String.init), card.pageCount.map { String(localized: "\($0) с.") }]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !edition.isEmpty { Text(edition).font(.caption).foregroundStyle(.secondary) }
                    if let isbn = card.isbn { Text(verbatim: "ISBN \(isbn)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary) }
                    if let source = card.source { Text(source.title).font(.caption2).foregroundStyle(.tertiary) }
                }
            }
            if presence.paper != nil {
                Label("Эта книга уже на бумажной полке", systemImage: "books.vertical").font(.caption).foregroundStyle(.orange)
            } else if presence.ebook != nil {
                Label("На полке есть электронная копия — свяжутся сами", systemImage: "link").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                Task { await addPaper(PaperBooks.make(from: card), title: card.title) }
            } label: {
                Label("На бумажную полку", systemImage: "books.vertical")
            }
            Button {
                Task { await addWish(card) }
            } label: {
                Label("В «Хочу прочитать»", systemImage: "bookmark")
            }
            Button("Поправить и добавить…") { draft = PaperBooks.make(from: card) }
        }
    }

    // MARK: Действия

    private func read(_ data: Data?) async {
        guard let data else { return }
        message = nil
        let found = await Task.detached(priority: .userInitiated) { () -> [String] in
            guard let image = ShelfPhotoReader.image(from: data) else { return [] }
            return (try? ShelfPhotoReader.isbns(in: image, languages: ShelfPhotoReader.languages())) ?? []
        }.value
        guard let first = found.first else {
            message = String(localized: "На снимке не нашлось ни штрихкода книги, ни ISBN. Снимите заднюю обложку ближе и ровнее.")
            return
        }
        await lookUp(first)
    }

    private func lookUp(_ text: String) async {
        guard let code = ISBN.parse(text) else {
            message = String(localized: "Это не ISBN: не сходится контрольная цифра. Проверьте цифры.")
            return
        }
        isbn = code
        typed = code
        cards = []
        message = nil
        isLooking = true
        defer { isLooking = false }
        do {
            cards = try await PaperCatalog.cards(isbn: code, lookup: MetadataLookup())
            if cards.isEmpty {
                message = String(localized: "Издание с ISBN \(code) не нашлось ни в Open Library, ни в FantLab.")
            }
        } catch {
            message = String(localized: "Каталоги не ответили. Проверьте подключение к интернету.")
        }
        let key = cards.first?.matchKey ?? BookMatching.Key(title: "", authors: [], isbn: code)
        presence = ShelfMatch.presence(key, books: await store.books(), paper: await store.paperBooks())
    }

    private func addPaper(_ book: PaperBook, title: String) async {
        do {
            _ = try await store.savePaperBook(book)
            finish(String(localized: "«\(title)» — на бумажной полке"))
        } catch {
            message = error.localizedDescription
        }
    }

    private func addWish(_ card: PaperCatalog.Card) async {
        let item = WishlistItem(title: card.title, authors: card.authors, series: card.series, seriesIndex: card.seriesIndex,
                                isbn: card.isbn, link: card.link, coverURL: card.coverURL)
        if await WishlistLink.save(item, to: store) != nil {
            finish(String(localized: "«\(card.title)» — в «Хочу прочитать»"))
        }
    }

    /// Добавили — готово к следующей книге.
    private func finish(_ text: String) {
        added = text
        cards = []
        isbn = nil
        typed = ""
        message = nil
        presence = ShelfMatch.Presence()
        onAdded()
    }
}

#if os(iOS)
/// Живой сканер штрихкодов VisionKit: EAN-13, первый книжный код закрывает экран.
struct BarcodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onCancel: () -> Void

    @MainActor static var isAvailable: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    func makeUIViewController(context: Context) -> UINavigationController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean13])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .cancel, primaryAction: UIAction { _ in context.coordinator.cancel() }
        )
        scanner.navigationItem.title = String(localized: "Наведите на штрихкод")
        try? scanner.startScanning()
        return UINavigationController(rootViewController: scanner)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    static func dismantleUIViewController(_ controller: UINavigationController, coordinator: Coordinator) {
        (controller.viewControllers.first as? DataScannerViewController)?.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onCancel: onCancel) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        let onCancel: () -> Void
        private var done = false

        init(onCode: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
            self.onCode = onCode
            self.onCancel = onCancel
        }

        func cancel() { onCancel() }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in addedItems {
                // Товарный штрихкод (не 978/979) пропускается: сканер ждёт книжный.
                if case .barcode(let barcode) = item, let payload = barcode.payloadStringValue, let isbn = ISBN.fromBarcode(payload) {
                    done = true
                    dataScanner.stopScanning()
                    onCode(isbn)
                    return
                }
            }
        }
    }
}
#endif
