#if canImport(UIKit)
import MBookLibrary
import MBookSharedUI
import SwiftUI

/// Карточка книги: что это за книга, где я в ней, в каких она коллекциях.
/// Отсюда же — поделиться файлом, поправить метаданные и удалить.
struct BookDetailView: View {
    let bookID: UUID
    let model: LibraryViewModel
    let onRead: (BookRecord) -> Void

    @State private var fileURL: URL?
    @State private var showsAnnotation = false
    @State private var editing = false
    @State private var findsMetadata = false
    @State private var marksChapters = false
    @State private var correctsText = false
    /// Слои чужих заметок: сколько их — для строки в карточке (ADR-063).
    @State private var layerCount = 0
    @State private var confirmsDelete = false
    @State private var newCollection: String?
    @State private var checkingSource = false
    @State private var sourceStatus: String?
    /// Тепловая карта (ADR-060) и главы для переходов из неё.
    @State private var heatmap: BookHeatmap?
    @State private var outline: BookOutline?
    /// Срок «дочитать к» (ADR-088).
    @State private var editsDeadline = false
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    /// Общая семейная полка (ADR-081): положить книгу туда.
    @Environment(FamilyShelfController.self) private var family: FamilyShelfController?
    @Environment(\.dismiss) private var dismiss

    /// Запись берём из модели каждый раз: после правки карточка показывает новое.
    private var record: BookRecord? { model.books.first { $0.id == bookID } }

    var body: some View {
        NavigationStack {
            Group {
                if let record {
                    content(record)
                } else {
                    ContentUnavailableView("Книги больше нет", systemImage: "book.closed")
                }
            }
            .navigationTitle("О книге")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово") { dismiss() } }
                if record != nil {
                    ToolbarItem(placement: .primaryAction) { Button("Изменить") { editing = true } }
                }
            }
            .sheet(isPresented: $editing) {
                if let record {
                    BookMetadataEditor(record: record, currentCover: model.covers.cached(record.id)) { edit in
                        Task { await model.apply(edit) }
                    }
                }
            }
            .sheet(isPresented: $editsDeadline) {
                if let record {
                    DeadlineEditor(store: model.store, book: record) { _ in Task { await model.refresh() } }
                }
            }
            .sheet(isPresented: $correctsText) {
                if let record { TextCorrectorView(store: model.store, bookID: record.id, title: record.title) }
            }
            .sheet(isPresented: $marksChapters) {
                if let record { ChapterMarkupView(store: model.store, bookID: record.id, title: record.title) }
            }
            .sheet(isPresented: $findsMetadata) {
                if let record {
                    MetadataLookupView(record: record, store: model.store, currentCover: model.covers.cached(record.id)) { id in
                        Task { await model.metadataChanged([id]) }
                    }
                }
            }
            .alert("Новая коллекция", isPresented: Binding(get: { newCollection != nil }, set: { if !$0 { newCollection = nil } })) {
                TextField("Название", text: Binding(get: { newCollection ?? "" }, set: { newCollection = $0 }))
                Button("Отмена", role: .cancel) { newCollection = nil }
                Button("Создать") {
                    let name = newCollection ?? ""
                    newCollection = nil
                    Task { await model.createCollection(named: name, with: record) }
                }
            }
            .confirmationDialog("Удалить книгу?", isPresented: $confirmsDelete, titleVisibility: .visible) {
                Button("Удалить книгу, закладки и цитаты", role: .destructive) {
                    guard let record else { return }
                    dismiss()
                    Task { await model.delete(record) }
                }
            } message: {
                Text("Файл книги удалится с устройства. Это не отменить.")
            }
            .task(id: bookID) {
                if let record { fileURL = await model.fileURL(for: record) }
                heatmap = await model.store.heatmap(for: bookID)
                outline = await model.store.outline(for: bookID)
                layerCount = await model.store.layers(for: bookID).count
            }
        }
    }

    private func content(_ record: BookRecord) -> some View {
        List {
            Section {
                header(record)
                actions(record)
            }
            .listRowSeparator(.hidden)

            deadline(record)

            // Что изменилось при последнем обновлении (ADR-111).
            VersionChangesSection(record: record, store: model.store) { locator in
                IntentRouter.shared.handoff = HandoffJump(bookID: record.id, locator: locator)
                dismiss()
                onRead(record)
            }

            // Прочтения книги, перечитывание и сравнение (ADR-099).
            ReadingPassesSection(record: record, store: model.store) {
                Task {
                    await model.refresh()
                    heatmap = await model.store.heatmap(for: bookID)
                }
            }

            if let annotation = record.annotation?.trimmingCharacters(in: .whitespacesAndNewlines), !annotation.isEmpty {
                Section("Аннотация") {
                    Text(annotation)
                        .lineLimit(showsAnnotation ? nil : 6)
                        .font(.callout)
                    if annotation.count > 300 {
                        Button(showsAnnotation ? String(localized: "Свернуть") : String(localized: "Читать дальше")) {
                            withAnimation { showsAnnotation.toggle() }
                        }
                        .font(.callout)
                    }
                }
            }

            if let heatmap, !record.format.isAudio {
                BookHeatmapSections(
                    heatmap: heatmap, current: record.isFinished ? nil : record.progression,
                    onGo: outline.map { outline in { progression in
                        // Книга откроется и перейдёт к месту, как по Handoff; прежнее место — в «Назад».
                        IntentRouter.shared.handoff = HandoffJump(bookID: record.id, locator: outline.locator(at: progression))
                        dismiss()
                        onRead(record)
                    } }
                )
            }

            // Книга на иностранном языке: насколько она трудна мне (ADR-087); на родном — блока нет.
            BookDifficultySection(record: record, store: model.store)

            // Сканы PDF и DjVu: распознавание текста (ADR-062) — блок виден только у них.
            OCRBookSection(record: record)

            if record.rating != nil || record.review != nil {
                Section("Мой отзыв") {
                    if let rating = record.rating {
                        HStack(spacing: 2) {
                            ForEach(1...5, id: \.self) { star in
                                Image(systemName: star <= rating ? "star.fill" : "star").foregroundStyle(.orange)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Оценка \(rating) из 5")
                    }
                    if let review = record.review { Text(review).font(.callout) }
                }
            }

            let series = Shelf.seriesBooks(of: record, in: model.books)
            if series.count > 1 {
                Section("Серия «\(record.series ?? "")»") {
                    let next = Shelf.nextInSeries(after: record, in: model.books)
                    ForEach(series) { book in
                        Button {
                            guard book.id != record.id else { return }
                            dismiss()
                            onRead(book)
                        } label: {
                            HStack {
                                Text(book.seriesIndex.map { $0 == $0.rounded() ? "\(Int($0))." : "\($0)." } ?? "•")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 24, alignment: .trailing)
                                Text(book.title)
                                    .fontWeight(book.id == record.id ? .semibold : .regular)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if book.id == next?.id {
                                    Text("Дальше").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                                } else if book.isFinished {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                } else if book.progression > 0.001 {
                                    Text("\(Int(book.progression * 100))%").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            // Новинки автора (ADR-116): следить или нет.
            ReleaseFollowSection(record: record)

            if !record.format.isAudio {
            Section {
                Picker("Перевод или оригинал", selection: Binding(
                    get: { record.pairedBookID },
                    set: { other in Task { await model.pair(record, with: other) } }
                )) {
                    Text("Нет").tag(UUID?.none)
                    ForEach(model.books.filter { $0.id != record.id && !$0.format.isAudio }.sorted { $0.sortTitle < $1.sortTitle }) { book in
                        Text(book.title).tag(UUID?.some(book.id))
                    }
                }
            } header: {
                Text("Параллельное чтение")
            } footer: {
                Text("Та же книга на другом языке: в читалке её можно открыть рядом — «Параллельно с переводом» в меню.")
            }
            }

            audioLink(record)

            Section("Коллекции") {
                let member = model.collections(containing: record)
                ForEach(model.collections) { collection in
                    Toggle(collection.name, isOn: Binding(
                        get: { member.contains(collection.id) },
                        set: { value in Task { await model.setBook(record, in: collection, member: value) } }
                    ))
                }
                Button("Новая коллекция…", systemImage: "plus") { newCollection = "" }
            }

            Section("Сведения") {
                if let series = record.series, !series.isEmpty {
                    LabeledContent("Серия", value: seriesLine(record, series: series))
                }
                LabeledContent("Формат", value: "\(record.format.isAudio ? record.format.title : record.format.rawValue.uppercased()) · \(size(record.fileSize))")
                if let duration = record.audioDuration {
                    LabeledContent("Длительность", value: ReadingStats.duration(duration))
                }
                if let narrator = record.narrator {
                    LabeledContent("Читает", value: narrator)
                }
                if let language = record.language, !language.isEmpty {
                    LabeledContent("Язык", value: Locale.current.localizedString(forLanguageCode: language) ?? language)
                }
                if let year = record.year {
                    LabeledContent("Год", value: String(year))
                }
                if let tags = record.tags, !tags.isEmpty {
                    LabeledContent("Жанры и теги", value: tags.joined(separator: ", "))
                }
                // Комиксы (ADR-092): кто что делал, издатель, рейтинг.
                ForEach(CreditRole.allCases, id: \.self) { role in
                    let names = (record.credits ?? []).filter { $0.kind == role }.map(\.name)
                    if !names.isEmpty { LabeledContent(role.title, value: names.joined(separator: ", ")) }
                }
                if let publisher = record.publisher {
                    LabeledContent("Издатель", value: publisher)
                }
                if let rating = record.ageRating {
                    LabeledContent("Возрастной рейтинг", value: rating)
                }
                LabeledContent("Добавлена", value: record.addedAt.formatted(date: .long, time: .omitted))
                if let source = record.sourceURL {
                    LabeledContent("Источник") {
                        Link(source.host() ?? source.absoluteString, destination: source)
                    }
                    if let updates, record.checksSource {
                        Button {
                            checkingSource = true
                            Task {
                                let update = await updates.check(record)
                                sourceStatus = update.map { String(localized: "Есть новая версия: \($0.summary). Обновить можно на полке.") } ?? String(localized: "Новой версии нет.")
                                checkingSource = false
                            }
                        } label: {
                            HStack {
                                Text("Проверить обновление")
                                if checkingSource { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(checkingSource)
                        if let sourceStatus { Text(sourceStatus).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
                if let opened = record.openedAt {
                    LabeledContent("Последнее чтение", value: opened.formatted(.relative(presentation: .named)))
                }
            }

            if !record.format.isAudio {
                Section {
                    ShareWithNotesMenu(record: record, store: model.store)
                    NavigationLink {
                        NotesLayersView(record: record, store: model.store) {
                            Task { layerCount = await model.store.layers(for: bookID).count }
                        }
                    } label: {
                        LabeledContent("Заметки других", value: layerCount > 0 ? "\(layerCount)" : "")
                    }
                } header: {
                    Text("Книга с заметками")
                } footer: {
                    Text("Файл .mbookshare: книга и ваши цитаты, закладки и рукописные заметки. Получатель увидит их отдельным слоем — не вперемешку со своими.")
                }
            }

            if let family, family.isConfigured, !record.format.isAudio {
                Section {
                    FamilyShelfPutButton(record: record)
                } footer: {
                    Text("Копия файла ляжет в общую папку «\(family.folderName ?? "")» — книгу увидят все участники полки. Ваши места чтения и цитаты остаются вашими.")
                }
            }

            // Разметка глав для TXT и самиздата без оглавления (ADR-085).
            if LibraryStore.canMarkChapters(record) {
                Section {
                    Button("Разметить главы…", systemImage: "list.bullet.indent") { marksChapters = true }
                } footer: {
                    Text("Если оглавления нет или вся книга — одна глава: найти заголовки по подсказкам или своему выражению. Файл не меняется.")
                }
            }

            // Исправить текст и PDF своей вёрсткой (ADR-109).
            if TextLayer.supports(record) {
                Section {
                    Button(record.format == .pdf ? String(localized: "Вашей вёрсткой и исправить текст…") : String(localized: "Исправить текст…"),
                           systemImage: "wand.and.stars") { correctsText = true }
                } footer: {
                    Text("Расклеить строки, тире и кавычки, «ё», дореформенная орфография, ошибки распознавания — с предпросмотром. Файл не меняется.")
                }
            }

            Section {
                Button("Найти сведения…", systemImage: "text.magnifyingglass") { findsMetadata = true }
            } footer: {
                if record.isComic {
                    Text("Серия и номер, сценаристы и художники, издатель, описание, обложка и вся серия по порядку из Metron, ComicVine, MangaUpdates или AniList — с выбором, что заменить.")
                } else {
                    Text("Название, авторы, цикл по порядку, аннотация, обложка и жанры из FantLab или Open Library — с выбором, что заменить.")
                }
            }

            Section {
                Button("Удалить книгу", systemImage: "trash", role: .destructive) { confirmsDelete = true }
            }
        }
    }

    /// Срок «дочитать к» (ADR-088): план и статус или кнопка «поставить».
    @ViewBuilder
    private func deadline(_ record: BookRecord) -> some View {
        if record.deadline != nil {
            Section {
                DeadlineSummaryView(store: model.store, book: record) { _ in Task { await model.refresh() } }
                Button("Изменить срок…", systemImage: "calendar") { editsDeadline = true }
            } header: {
                Text("Дочитать к сроку")
            }
        } else if !record.isFinished {
            Section {
                Button("Дочитать к сроку…", systemImage: "calendar.badge.clock") { editsDeadline = true }
            } footer: {
                Text("Сколько читать в день — по вашему темпу; план пересчитывается каждый день.")
            }
        }
    }

    private func header(_ record: BookRecord) -> some View {
        HStack(alignment: .top, spacing: 16) {
            DetailCover(record: record, model: model)
                .frame(width: 110, height: 165)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            VStack(alignment: .leading, spacing: 6) {
                Text(record.title).font(.title3.weight(.semibold))
                Text(record.authorLine).foregroundStyle(.secondary)
                if let series = record.series, !series.isEmpty {
                    Text(seriesLine(record, series: series)).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                progress(record)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func progress(_ record: BookRecord) -> some View {
        if record.isFinished {
            Label("Прочитана", systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.green)
        } else if record.progression > 0.001 {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: record.progression)
                Text("Прочитано \(Int((record.progression * 100).rounded()))%")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Не начата").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func actions(_ record: BookRecord) -> some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
                onRead(record)
            } label: {
                Text(record.progression > 0.001 && !record.isFinished
                     ? String(localized: "Продолжить")
                     : (record.format.isAudio ? String(localized: "Слушать") : String(localized: "Читать")))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            if let fileURL {
                ShareLink(item: fileURL) {
                    Image(systemName: "square.and.arrow.up")
                        .frame(minWidth: 28)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Поделиться файлом книги")
            }
        }
        .controlSize(.large)
    }

    /// Книга и аудиокнига: у текста выбирают аудиоверсию, у аудиокниги — её текст.
    @ViewBuilder
    private func audioLink(_ record: BookRecord) -> some View {
        let candidates = model.books.filter { $0.id != record.id && $0.format.isAudio != record.format.isAudio }
            .sorted { $0.sortTitle < $1.sortTitle }
        if !candidates.isEmpty {
            Section {
                if record.format.isAudio {
                    Picker("Текст книги", selection: Binding(
                        get: { model.books.first { $0.audiobookID == record.id }?.id },
                        set: { text in
                            Task {
                                if let current = model.books.first(where: { $0.audiobookID == record.id }) {
                                    await model.linkAudiobook(text: current.id, audio: nil)
                                }
                                if let text { await model.linkAudiobook(text: text, audio: record.id) }
                            }
                        }
                    )) {
                        Text("Нет").tag(UUID?.none)
                        ForEach(candidates) { book in Text(book.title).tag(UUID?.some(book.id)) }
                    }
                } else {
                    Picker("Аудиоверсия", selection: Binding(
                        get: { record.audiobookID },
                        set: { audio in Task { await model.linkAudiobook(text: record.id, audio: audio) } }
                    )) {
                        Text("Нет").tag(UUID?.none)
                        ForEach(candidates) { book in Text(book.title).tag(UUID?.some(book.id)) }
                    }
                }
            } header: {
                Text("Книга и аудиокнига")
            } footer: {
                Text("«Слушать с этого места» в меню читалки и «Читать с этого места» в проигрывателе — место подбирается примерно, по доле главы или книги.")
            }
        }
    }

    private func seriesLine(_ record: BookRecord, series: String) -> String {
        guard let index = record.seriesIndex else { return series }
        let number = index == index.rounded() ? String(Int(index)) : String(index)
        return String(localized: "\(series) · книга \(number)")
    }

    private func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Обложка в карточке книги: из кэша полки или с диска.
private struct DetailCover: View {
    let record: BookRecord
    let model: LibraryViewModel
    @State private var loaded: UIImage?

    var body: some View {
        BookCoverView.Cover(record: record, image: loaded ?? model.coverImage(record.id))
            .task(id: model.coverRevision) { loaded = await model.loadCover(record) }
    }
}

#endif
