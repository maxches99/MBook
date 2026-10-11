import CoreGraphics
import MBookDomain
import MBookLibrary
import MBookOCR
import MBookSearch
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// «Бумага ↔ экран» (ADR-097): снимок бумажной страницы, фото из «Фото», файл или
/// текст руками → то же место в электронной копии. В читалке ищет в открытой книге
/// и умеет запомнить номер бумажной страницы; на полке — по всей библиотеке.
/// iOS и Mac — один вид; живая камера — только там, где она есть (iPhone, iPad).
public struct PaperPageFinderView: View {
    public enum Scope {
        /// Вся библиотека: найти и книгу, и место.
        case library(books: [BookRecord])
        /// Открытая книга: место, номер бумажной страницы и отметки.
        case book(record: BookRecord, document: any BookDocument, progression: Double)
    }

    let scope: Scope
    let lookup: PaperLookup
    /// Выбрали место; второе — номер бумажной страницы, если его ввели (только в книге).
    let onPick: (PaperMatch, Int?) -> Void
    /// Отметки бумажного издания открытой книги и их снятие.
    let edition: PaperEdition?
    let onRemoveCalibration: ((UUID) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var pageNumber = ""
    @State private var verdict: PaperMatcher.Verdict?
    @State private var isRecognizing = false
    @State private var isSearching = false
    @State private var message: String?
    @State private var photo: PhotosPickerItem?
    @State private var showsCamera = false
    @State private var showsFileImporter = false

    public init(
        scope: Scope, lookup: PaperLookup = PaperLookup(), edition: PaperEdition? = nil,
        onRemoveCalibration: ((UUID) -> Void)? = nil, onPick: @escaping (PaperMatch, Int?) -> Void
    ) {
        self.scope = scope
        self.lookup = lookup
        self.edition = edition
        self.onRemoveCalibration = onRemoveCalibration
        self.onPick = onPick
    }

    private var isBook: Bool {
        if case .book = scope { return true }
        return false
    }

    private var bookLanguage: String? {
        if case .book(let record, let document, _) = scope { return record.language ?? document.metadata.language }
        return nil
    }

    public var body: some View {
        NavigationStack {
            Form {
                sourceSection
                textSection
                if let verdict { resultSection(verdict) }
                if isBook { calibrationSection }
            }
            .formStyle(.grouped)
            .navigationTitle("По бумажной странице")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Найти") { Task { await search() } }
                        .disabled(!PaperFragment(text).isUsable || isSearching || isRecognizing)
                }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    let data = try? await item.loadTransferable(type: Data.self)
                    photo = nil
                    await recognize(data)
                }
            }
            .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                let access = url.startAccessingSecurityScopedResource()
                let data = try? Data(contentsOf: url)
                if access { url.stopAccessingSecurityScopedResource() }
                Task { await recognize(data) }
            }
            #if canImport(UIKit)
            .fullScreenCover(isPresented: $showsCamera) {
                CameraCapture { image in
                    showsCamera = false
                    guard let image else { return }
                    let data = image.jpegData(compressionQuality: 0.9)
                    Task { await recognize(data) }
                }
                .ignoresSafeArea()
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    // MARK: - Откуда текст

    private var sourceSection: some View {
        Section {
            #if canImport(UIKit)
            if CameraCapture.isAvailable {
                Button { showsCamera = true } label: { Label("Снять страницу", systemImage: "camera") }
            }
            #endif
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Снимок из «Фото»", systemImage: "photo.on.rectangle")
            }
            Button { showsFileImporter = true } label: { Label("Снимок из файла…", systemImage: "folder") }
            if isRecognizing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Распознаю текст…").foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text(isBook
                 ? "Наведите камеру на страницу бумажной книги — MBook откроет то же место здесь. Текст распознаётся на устройстве."
                 : "Наведите камеру на страницу бумажной книги — MBook найдёт книгу на полке и то же место в ней. Текст распознаётся на устройстве.")
        }
    }

    private var textSection: some View {
        Section {
            TextEditor(text: $text)
                .frame(minHeight: 120)
                .font(.callout)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Или введите несколько строк со страницы")
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
            if isSearching {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Ищу…").foregroundStyle(.secondary)
                }
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
            }
        } header: {
            Text("Текст страницы")
        } footer: {
            Text("Хватит двух-трёх строк. Ошибки распознавания, переносы и другое издание не мешают.")
        }
    }

    // MARK: - Что нашлось

    @ViewBuilder
    private func resultSection(_ verdict: PaperMatcher.Verdict) -> some View {
        switch verdict {
        case .found(let match):
            Section("Нашлось") { row(match) }
            if isBook { pageNumberSection }
        case .candidates(let list):
            Section {
                ForEach(list) { row($0) }
            } header: {
                Text("Похоже на одно из этих мест")
            } footer: {
                Text("Уверенного совпадения нет — выберите своё место. Снимок поровнее и покрупнее помогает.")
            }
            if isBook { pageNumberSection }
        case .notFound:
            Section {
                Text(isBook ? "В этой книге такого текста не нашлось." : "Ни в одной книге на полке такого текста не нашлось.")
                    .foregroundStyle(.secondary)
            } footer: {
                if !isBook {
                    Text("Ищется по книгам, которые уже в индексе поиска по библиотеке.")
                }
            }
        }
    }

    private func row(_ match: PaperMatch) -> some View {
        Button {
            onPick(match, Int(pageNumber.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil })
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if case .library(let books) = scope, let record = books.first(where: { $0.id == match.bookID }) {
                    Text(record.title).font(.headline).lineLimit(2)
                    if !record.authorLine.isEmpty {
                        Text(record.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Text(LibraryTextSearchView.highlighted(match.context, [match.highlight]))
                    .font(.callout)
                    .lineLimit(5)
                Text("Совпадение \(Int((match.score * 100).rounded())) %")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Бумажное издание

    private var pageNumberSection: some View {
        Section {
            TextField("Номер этой страницы", text: $pageNumber)
            #if os(iOS)
                .keyboardType(.numberPad)
            #endif
        } footer: {
            Text("Необязательно. По одному-двум номерам MBook подскажет страницу бумажного издания для любого места книги.")
        }
    }

    @ViewBuilder
    private var calibrationSection: some View {
        if let edition, !edition.isEmpty, case .book(_, _, let progression) = scope {
            Section {
                if let estimate = edition.estimate(at: progression) {
                    LabeledContent("Сейчас", value: estimate.text)
                }
                ForEach(edition.ordered) { calibration in
                    HStack {
                        Text("Стр. \(calibration.page)")
                        Spacer()
                        Text(calibration.progression.formatted(.percent.precision(.fractionLength(0))))
                            .foregroundStyle(.secondary)
                        if let onRemoveCalibration {
                            Button(role: .destructive) { onRemoveCalibration(calibration.id) } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Удалить отметку")
                        }
                    }
                }
            } header: {
                Text("Бумажное издание")
            } footer: {
                Text("Номер страницы оценивается по доле текста между отметками. Показать его можно в подвале читалки: нажмите на номер страницы.")
            }
        }
    }

    // MARK: - Работа

    private func recognize(_ data: Data?) async {
        guard let data else {
            message = String(localized: "Снимок не открылся.")
            return
        }
        isRecognizing = true
        message = nil
        verdict = nil
        let languages = OCRLanguages.languages(forBookLanguage: bookLanguage, supported: VisionPageRecognizer.supportedLanguages())
        let recognized: String? = await Task.detached(priority: .userInitiated) {
            guard let image = PaperPageText.image(from: data) else { return nil }
            return try? PaperPageText.recognize(image, languages: languages)
        }.value
        isRecognizing = false
        guard let recognized, !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = String(localized: "Текст на снимке не распознался. Снимите страницу ближе и при хорошем свете.")
            return
        }
        text = recognized
        await search()
    }

    private func search() async {
        let fragment = PaperFragment(text)
        guard fragment.isUsable else {
            message = String(localized: "Слишком мало текста — нужно хотя бы шесть слов.")
            return
        }
        isSearching = true
        message = nil
        let found: [PaperMatch]
        switch scope {
        case .library(let books):
            let shelf = Set(books.map(\.id))
            found = await lookup.find(fragment).filter { shelf.contains($0.bookID) }
        case .book(let record, let document, _):
            found = await lookup.find(fragment, record: record, document: document)
        }
        isSearching = false
        verdict = PaperMatcher.verdict(found)
    }
}

#if canImport(UIKit)
/// Снимок камерой: системный экран съёмки, без своей обработки кадра.
struct CameraCapture: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (UIImage?) -> Void

        init(onFinish: @escaping (UIImage?) -> Void) {
            self.onFinish = onFinish
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onFinish(nil)
        }
    }
}
#endif

/// Поиск по бумажной странице с полки: нашлось — книга открывается на этом месте,
/// с подсветкой, как у поиска по библиотеке.
public struct LibraryPaperFinder: View {
    let books: [BookRecord]
    let onOpen: (BookRecord) -> Void

    public init(books: [BookRecord], onOpen: @escaping (BookRecord) -> Void) {
        self.books = books
        self.onOpen = onOpen
    }

    public var body: some View {
        PaperPageFinderView(scope: .library(books: books)) { match, _ in
            guard let record = books.first(where: { $0.id == match.bookID }) else { return }
            // Первое слово совпавшего: по нему просмотрщики PDF и DjVu подсвечивают место на странице.
            let matched = (match.context as NSString).substring(with: match.highlight)
            let word = matched.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init) ?? matched
            IntentRouter.shared.textJump = LibrarySearchJump(bookID: record.id, hit: match.searchHit, text: word)
            onOpen(record)
        }
    }
}
