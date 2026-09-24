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
    @State private var confirmsDelete = false
    @State private var newCollection: String?
    @State private var checkingSource = false
    @State private var sourceStatus: String?
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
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
                if let record { BookEditView(record: record) { edited in Task { await model.update(edited) } } }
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

            if let annotation = record.annotation?.trimmingCharacters(in: .whitespacesAndNewlines), !annotation.isEmpty {
                Section("Аннотация") {
                    Text(annotation)
                        .lineLimit(showsAnnotation ? nil : 6)
                        .font(.callout)
                    if annotation.count > 300 {
                        Button(showsAnnotation ? "Свернуть" : "Читать дальше") {
                            withAnimation { showsAnnotation.toggle() }
                        }
                        .font(.callout)
                    }
                }
            }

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
                LabeledContent("Формат", value: "\(record.format.rawValue.uppercased()) · \(size(record.fileSize))")
                if let language = record.language, !language.isEmpty {
                    LabeledContent("Язык", value: Locale.current.localizedString(forLanguageCode: language) ?? language)
                }
                LabeledContent("Добавлена", value: record.addedAt.formatted(date: .long, time: .omitted))
                if let source = record.sourceURL {
                    LabeledContent("Источник") {
                        Link(source.host() ?? source.absoluteString, destination: source)
                    }
                    if let updates {
                        Button {
                            checkingSource = true
                            Task {
                                let update = await updates.check(record)
                                sourceStatus = update.map { "Есть новая версия: \($0.summary). Обновить можно на полке." } ?? "Новой версии нет."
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

            Section {
                Button("Удалить книгу", systemImage: "trash", role: .destructive) { confirmsDelete = true }
            }
        }
    }

    private func header(_ record: BookRecord) -> some View {
        HStack(alignment: .top, spacing: 16) {
            BookCoverView.Cover(record: record, image: model.covers[record.id])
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
                Text(record.progression > 0.001 && !record.isFinished ? "Продолжить" : "Читать")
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

    private func seriesLine(_ record: BookRecord, series: String) -> String {
        guard let index = record.seriesIndex else { return series }
        let number = index == index.rounded() ? String(Int(index)) : String(index)
        return "\(series) · книга \(number)"
    }

    private func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Правка метаданных: у самиздата и конвертеров они бывают какими угодно.
struct BookEditView: View {
    let record: BookRecord
    let onSave: (BookRecord) -> Void

    @State private var title = ""
    @State private var authors = ""
    @State private var series = ""
    @State private var seriesIndex = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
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
                        .keyboardType(.decimalPad)
                }
            }
            .navigationTitle("Изменить")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        var edited = record
                        edited.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        edited.authors = authors.split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        let seriesName = series.trimmingCharacters(in: .whitespacesAndNewlines)
                        edited.series = seriesName.isEmpty ? nil : seriesName
                        edited.seriesIndex = seriesName.isEmpty ? nil
                            : Double(seriesIndex.replacingOccurrences(of: ",", with: "."))
                        onSave(edited)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                title = record.title
                authors = record.authors.joined(separator: ", ")
                series = record.series ?? ""
                seriesIndex = record.seriesIndex.map { $0 == $0.rounded() ? String(Int($0)) : String($0) } ?? ""
            }
        }
    }
}
#endif
