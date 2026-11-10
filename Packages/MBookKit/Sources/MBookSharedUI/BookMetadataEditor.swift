import ImageIO
import MBookLibrary
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Что поправили в книге: запись и, если трогали, обложку.
public struct BookEdit: Sendable {
    public var record: BookRecord
    /// nil — обложку не трогали; .some(nil) — убрали; .some(data) — новая.
    public var cover: Data??
}

/// Правка метаданных: у самиздата и конвертеров они бывают какими угодно —
/// royallib подписывает переводчика автором, ficbook пишет «Без названия».
public struct BookMetadataEditor: View {
    let record: BookRecord
    let currentCover: CGImage?
    let onSave: (BookEdit) -> Void

    @State private var title = ""
    @State private var authors = ""
    @State private var series = ""
    @State private var seriesIndex = ""
    @State private var annotation = ""
    @State private var language = ""
    @State private var year = ""
    @State private var tags = ""
    @State private var rightToLeft = false
    /// Сведения о публикации (ADR-118); раздел виден у научных записей или по кнопке.
    @State private var scholarly = ScholarlyDraft()
    @State private var showsScholarly = false
    @State private var cover: Data??
    @State private var photo: PhotosPickerItem?
    @State private var isPickingFile = false
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, currentCover: CGImage?, onSave: @escaping (BookEdit) -> Void) {
        self.record = record
        self.currentCover = currentCover
        self.onSave = onSave
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Обложка") {
                    HStack(alignment: .top, spacing: 16) {
                        coverPreview
                            .frame(width: 80, height: 120)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
                        VStack(alignment: .leading, spacing: 10) {
                            PhotosPicker("Из фото", selection: $photo, matching: .images)
                            Button("Из файлов…") { isPickingFile = true }
                            if previewImage != nil {
                                Button("Убрать", role: .destructive) { cover = .some(nil) }
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Section("Название") { TextField("Название", text: $title, axis: .vertical) }
                Section {
                    TextField("Авторы", text: $authors, axis: .vertical)
                } header: {
                    Text("Авторы")
                } footer: {
                    Text("Несколько авторов — через запятую.")
                }
                Section("Серия") {
                    TextField("Название серии", text: $series)
                    TextField("Номер в серии", text: $seriesIndex)
                }
                Section {
                    TextField("Аннотация", text: $annotation, axis: .vertical).lineLimit(3...10)
                    TextField("Язык (ru, en…)", text: $language)
                    TextField("Год", text: $year)
                    TextField("Жанры и теги через запятую", text: $tags, axis: .vertical)
                } header: {
                    Text("О книге")
                } footer: {
                    Text("По языку выбираются переносы и голос для чтения вслух.")
                }
                if !record.isComic, !record.format.isAudio {
                    if showsScholarly {
                        ScholarlyMetadataSection(draft: $scholarly, onWork: fillFromWork)
                    } else {
                        Section {
                            Button("Сведения о публикации…", systemImage: "graduationcap") { showsScholarly = true }
                        } footer: {
                            Text("DOI, журнал, том, страницы — для ссылок на источник и списка литературы.")
                        }
                    }
                }
                if record.isComic {
                    Section {
                        Toggle("Справа налево", isOn: $rightToLeft)
                    } header: {
                        Text("Комикс")
                    } footer: {
                        Text("Для манги: листать справа налево, в развороте первая страница — правая.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Изменить")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        onSave(BookEdit(record: edited, cover: cover))
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .fileImporter(isPresented: $isPickingFile, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) { cover = .some(Self.prepareCover(data)) }
            }
            .onChange(of: photo) { _, item in
                Task {
                    if let data = try? await item?.loadTransferable(type: Data.self) { cover = .some(Self.prepareCover(data)) }
                }
            }
            .onAppear(perform: fill)
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    private var edited: BookRecord {
        var edited = record
        edited.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.authors = authors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let seriesName = series.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.series = seriesName.isEmpty ? nil : seriesName
        edited.seriesIndex = seriesName.isEmpty ? nil : Double(seriesIndex.replacingOccurrences(of: ",", with: "."))
        let text = annotation.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.annotation = text.isEmpty ? nil : text
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        edited.language = lang.isEmpty ? nil : lang
        edited.year = Int(year.trimmingCharacters(in: .whitespacesAndNewlines))
        let tagList = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        edited.tags = tagList.isEmpty ? nil : tagList
        // Направление — только если его трогали: иначе «как в файле» осталось бы как есть.
        if record.isComic, rightToLeft != (record.rightToLeft ?? false) { edited.rightToLeft = rightToLeft }
        if showsScholarly { scholarly.apply(to: &edited) }
        return edited
    }

    private var previewImage: CGImage? {
        switch cover {
        case .none: currentCover
        case .some(.none): nil
        case .some(.some(let data)): Self.image(data)
        }
    }

    @ViewBuilder
    private var coverPreview: some View {
        if let image = previewImage {
            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
        } else {
            LinearGradient(colors: [.indigo.opacity(0.8), .teal.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(Image(systemName: "book.closed").foregroundStyle(.white))
        }
    }

    private func fill() {
        guard title.isEmpty else { return }
        title = record.title
        authors = record.authors.joined(separator: ", ")
        series = record.series ?? ""
        seriesIndex = record.seriesIndex.map { $0 == $0.rounded() ? String(Int($0)) : String($0) } ?? ""
        annotation = record.annotation ?? ""
        language = record.language ?? ""
        year = record.year.map(String.init) ?? ""
        tags = (record.tags ?? []).joined(separator: ", ")
        rightToLeft = record.rightToLeft ?? false
        scholarly = ScholarlyDraft(record: record)
        showsScholarly = record.scholarly != nil || record.isArticle == true
    }

    /// «Заполнить по DOI»: пустые поля книги — из Crossref или arXiv.
    private func fillFromWork(_ work: ScholarlyWork) {
        if let workYear = work.year { year = String(workYear) }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title == (record.fileName as NSString).deletingPathExtension,
           !work.title.isEmpty {
            title = work.title
        }
        if authors.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !work.authors.isEmpty {
            authors = work.authorLine.joined(separator: ", ")
        }
        if annotation.isEmpty, let abstract = work.abstract { annotation = abstract }
        if language.isEmpty, let workLanguage = work.language { language = workLanguage }
    }

    static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Обложка — не больше 1200 точек по длинной стороне, в JPEG: фото с
    /// телефона весит мегабайты, а на полке оно размером с марку.
    static func prepareCover(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1200,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
