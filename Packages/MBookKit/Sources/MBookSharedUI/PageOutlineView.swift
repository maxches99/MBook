import MBookDomain
import MBookFormats
import MBookLibrary
import MBookOCR
import SwiftUI

/// Оглавление просмотрщиков PDF и DjVu (ADR-113). Своё оглавление файла (outline, NAVM) —
/// как есть. Без него — собранное по тексту страниц, с пометкой «собрано автоматически»,
/// печатными номерами («стр. 120») и правками: переименовать, удалить, добавить пункт с
/// текущей страницы. Переход «на страницу книги» — по печатному номеру.
struct PageOutlineView: View {
    let record: BookRecord
    let library: LibraryStore
    /// Оглавление файла, плоским списком с уровнями.
    let fileOutline: [TOCEntry]
    let currentPage: Int
    let pageCount: Int
    let go: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    private let center = AutoTOCCenter.shared
    private let ocr = OCRCenter.shared
    @State private var renaming: AutoTOC.Entry?
    @State private var newTitle = ""
    @State private var adding = false
    @State private var printedPage = ""

    private var toc: AutoTOC? { center.toc(for: record.id) }

    var body: some View {
        NavigationStack {
            List {
                if !fileOutline.isEmpty {
                    Section {
                        ForEach(fileOutline) { entry in
                            row(title: entry.title, level: entry.level, trailing: Text("\(entry.spineIndex + 1)"), page: entry.spineIndex)
                        }
                    }
                } else {
                    automatic
                }
            }
            .navigationTitle("Оглавление")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово") { dismiss() } }
                if fileOutline.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Menu("Ещё", systemImage: "ellipsis.circle") {
                            Button("Добавить текущую страницу", systemImage: "plus") {
                                newTitle = ""
                                adding = true
                            }
                            Button("Собрать заново", systemImage: "arrow.clockwise") { center.rebuild(record, library: library) }
                                .disabled(center.isBusy(record.id))
                        }
                    }
                }
            }
            .alert("Название пункта", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Название", text: $newTitle)
                Button("Сохранить") {
                    if let entry = renaming { center.rename(entry.id, to: newTitle, bookID: record.id, library: library) }
                    renaming = nil
                }
                Button("Отменить", role: .cancel) { renaming = nil }
            }
            .alert("Пункт со страницы \(currentPage + 1)", isPresented: $adding) {
                TextField("Название", text: $newTitle)
                Button("Добавить") {
                    center.add(title: newTitle, page: currentPage, pageCount: pageCount, bookID: record.id, library: library)
                }
                Button("Отменить", role: .cancel) {}
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 480, idealHeight: 620)
        #endif
        .task(id: record.id) {
            if fileOutline.isEmpty { center.prepare(record, library: library) }
        }
        .onChange(of: ocr.state(for: record.id)) { _, state in
            guard fileOutline.isEmpty else { return }
            switch state {
            case .running: center.recognitionChanged(record, library: library, finished: false)
            case .done, .paused: center.recognitionChanged(record, library: library, finished: true)
            default: break
            }
        }
    }

    // MARK: - Собранное по тексту

    @ViewBuilder
    private var automatic: some View {
        Section {
            status
            if let toc, toc.map.isEmpty == false || !toc.entries.isEmpty {
                HStack {
                    TextField("Страница книги", text: $printedPage)
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        #endif
                        .onSubmit(goToPrinted)
                    Button("Перейти", action: goToPrinted)
                        .disabled(PrintedLabel.parse(printedPage) == nil)
                }
            }
        } footer: {
            footer
        }
        if let toc, !toc.entries.isEmpty {
            Section {
                ForEach(toc.entries) { entry in
                    row(title: entry.title, level: entry.level, trailing: trailing(entry), page: entry.page)
                        .contextMenu { actions(entry) }
                        .swipeActions(edge: .trailing) {
                            Button("Удалить", systemImage: "trash", role: .destructive) {
                                center.remove(entry.id, bookID: record.id, library: library)
                            }
                            Button("Переименовать", systemImage: "pencil") { startRename(entry) }
                        }
                }
            } header: {
                Label("Собрано автоматически", systemImage: "wand.and.stars")
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch center.phase(for: record.id) {
        case .building:
            Label { Text("Собираю оглавление по тексту страниц…") } icon: { ProgressView().controlSize(.small) }
        case .recognizing(let done, let total):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                Text("Распознаю страницы для оглавления: \(done) из \(total)")
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            Button("Остановить", systemImage: "pause") { center.cancel(record.id) }
        case .needsFullRecognition:
            Text("В начале и в конце книги страницы «Содержание» нет. Заголовки глав найдутся, когда будет распознана вся книга.")
                .font(.footnote)
            recognizeWholeBook
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
            if center.canCollect(record.id) { collectButton }
        case .idle:
            if toc == nil, center.isBusy(record.id) {
                Label { Text("Собираю оглавление по тексту страниц…") } icon: { ProgressView().controlSize(.small) }
            } else if toc?.entries.isEmpty != false {
                Text(toc == nil ? "Оглавления в файле нет." : "По тексту страниц оглавление не нашлось.")
                    .foregroundStyle(.secondary)
                if center.canCollect(record.id) { collectButton }
            } else if center.canCollect(record.id) {
                collectButton
            }
        }
    }

    private var collectButton: some View {
        Button("Собрать оглавление", systemImage: "text.viewfinder") { center.collect(record, library: library) }
    }

    @ViewBuilder
    private var recognizeWholeBook: some View {
        switch ocr.state(for: record.id) {
        case .available, .paused, .failed:
            Button("Распознать всю книгу", systemImage: "text.viewfinder") { ocr.start(record) }
        case .running(let progress):
            Text("Распознано \(progress.done) из \(progress.total) страниц — оглавление соберётся по ходу.")
                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let toc, !toc.entries.isEmpty {
            switch toc.source {
            case .contents:
                let unverified = toc.entries.filter { !$0.verified }.count
                if unverified > 0 {
                    Text("По странице «Содержание». Пунктов, которые не сверены с заголовком на странице: \(unverified) — их страница посчитана по номерам в колонтитулах.")
                } else {
                    Text("По странице «Содержание», каждый пункт сверен с заголовком на своей странице.")
                }
            case .headings, .none:
                Text("По заголовкам на страницах: крупный или жирный шрифт, «Глава», «Часть», римские цифры. Лишнее можно удалить, недостающее — добавить с текущей страницы.")
            }
        } else if (center.missing[record.id] ?? 0) > 0, center.canCollect(record.id) {
            Text("Это скан: текста на страницах нет. «Собрать оглавление» распознает на устройстве начало и конец книги — там обычно «Содержание» — и несколько страниц для проверки.")
        }
    }

    private func trailing(_ entry: AutoTOC.Entry) -> Text {
        if let printed = entry.printed { return Text("стр. \(printed.description)") }
        return Text("\(entry.page + 1)")
    }

    @ViewBuilder
    private func actions(_ entry: AutoTOC.Entry) -> some View {
        Button("Переименовать", systemImage: "pencil") { startRename(entry) }
        Button("Удалить", systemImage: "trash", role: .destructive) { center.remove(entry.id, bookID: record.id, library: library) }
    }

    private func startRename(_ entry: AutoTOC.Entry) {
        newTitle = entry.title
        renaming = entry
    }

    private func row(title: String, level: Int, trailing: Text, page: Int) -> some View {
        Button {
            go(page)
            dismiss()
        } label: {
            HStack {
                Text(title)
                    .padding(.leading, CGFloat(min(level, 3)) * 16)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer()
                trailing
                    .font(.footnote).monospacedDigit()
                    .foregroundStyle(page == currentPage ? Color.accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func goToPrinted() {
        guard let label = PrintedLabel.parse(printedPage), let toc else { return }
        let page = toc.map.page(for: label) ?? (label.isRoman ? nil : label.value - 1)
        guard let page else { return }
        go(min(max(page, 0), pageCount - 1))
        dismiss()
    }
}

/// Печатный номер текущей страницы в плашке просмотрщика («стр. 120»), когда он известен по
/// колонтитулам и собранному оглавлению (ADR-113).
struct PrintedPageChip: View {
    let bookID: UUID
    let page: Int
    private let center = AutoTOCCenter.shared

    var body: some View {
        if let label = center.toc(for: bookID)?.map.label(forPage: page) {
            Text("стр. \(label.description)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}
