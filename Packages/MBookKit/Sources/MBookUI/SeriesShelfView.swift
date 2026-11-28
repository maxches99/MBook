#if canImport(UIKit)
import MBookLibrary
import MBookSharedUI
import SwiftUI

/// Серия с полки, открытая из стопки (ADR-115): выпуски по порядку, «Продолжить»,
/// выбор по одному и диапазоном, дозагрузка из файлов или с сайта, откуда качали главы.
struct SeriesShelfView<Actions: View>: View {
    let name: String
    let model: LibraryViewModel
    let downloads: DownloadCenter
    let open: (BookRecord) -> Void
    @ViewBuilder let actions: (BookRecord) -> Actions

    @State private var isSelecting = false
    @State private var selected: Set<UUID> = []
    @State private var choosingRange = false
    @State private var isImporting = false
    @State private var showsSource = false
    @State private var confirmsDelete = false
    @State private var showsDownloads = false

    private static var columns: [GridItem] { [GridItem(.adaptive(minimum: 104, maximum: 160), spacing: 16)] }

    var body: some View {
        Group {
            if let stack = model.seriesStack(named: name) {
                content(stack)
            } else {
                // Удалили все выпуски — серии больше нет.
                ContentUnavailableView("Серии больше нет на полке", systemImage: "books.vertical")
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: BookFileTypes.importTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await model.importBooks(at: urls, intoSeries: name) }
            }
        }
    }

    private func content(_ stack: SeriesStack) -> some View {
        ScrollView {
            header(stack)
                .padding(.horizontal, 18)
                .padding(.top, 8)
            LazyVGrid(columns: Self.columns, spacing: 20) {
                ForEach(stack.books) { record in
                    issue(record, in: stack)
                }
                // Догружаемые выпуски — полупрозрачными, пока не встанут на полку.
                if let origin = stack.origin {
                    ForEach(downloads.pendingChapters(series: origin.series)) { chapter in
                        pendingIssue(chapter, in: stack)
                    }
                }
            }
            .padding(18)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { addMenu(stack) }
            ToolbarItem(placement: .primaryAction) {
                Button(isSelecting ? "Готово" : "Выбрать") {
                    isSelecting.toggle()
                    selected = []
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting { selectionBar(stack) }
        }
        .sheet(isPresented: $showsDownloads) {
            DownloadsListView(downloads: downloads)
        }
        .sheet(isPresented: $choosingRange) {
            IssueRangeSheet(
                numbers: stack.books.map(stack.number(of:)),
                skippable: stack.books.map(\.isFinished),
                skipTitle: "Пропустить прочитанные"
            ) { range, skipFinished in
                selected = Set(stack.books(in: range).filter { !(skipFinished && $0.isFinished) }.map(\.id))
            }
        }
        .sheet(isPresented: $showsSource) {
            if let origin = stack.origin {
                NavigationStack {
                    RuleSeriesOriginView(origin: origin, title: stack.name, downloads: downloads)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { showsSource = false } }
                        }
                }
                // Закрыли карточку — скачанные главы уже на полке.
                .onDisappear { Task { await model.refresh() } }
            }
        }
        .confirmationDialog(
            String(localized: "Удалить выпуски: \(selected.count)?"),
            isPresented: $confirmsDelete, titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                let records = stack.books.filter { selected.contains($0.id) }
                selected = []
                isSelecting = false
                Task { await model.delete(records) }
            }
        } message: {
            Text("Файлы, место чтения и заметки этих выпусков удалятся с устройства.")
        }
    }

    private func header(_ stack: SeriesStack) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                SeriesHeaderCover(record: stack.cover, model: model)
                    .frame(width: 96, height: 136)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(stack.name).font(.title3.weight(.semibold))
                    if !stack.authors.isEmpty {
                        Text(stack.authors.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("Выпусков: \(stack.books.count), прочитано: \(stack.finishedCount)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if !stack.missingNumbers.isEmpty {
                        Text("Не хватает: \(Self.list(stack.missingNumbers))")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            }
            if let next = stack.next {
                Button {
                    open(next)
                } label: {
                    Label(next.progression > 0.001
                          ? String(localized: "Продолжить: № \(Self.number(stack.number(of: next)))")
                          : String(localized: "Читать: № \(Self.number(stack.number(of: next)))"),
                          systemImage: "book")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder
    private func issue(_ record: BookRecord, in stack: SeriesStack) -> some View {
        let isChosen = selected.contains(record.id)
        Button {
            if isSelecting {
                if isChosen { selected.remove(record.id) } else { selected.insert(record.id) }
            } else {
                open(record)
            }
        } label: {
            ShelfBookCover(record: record, model: model)
                .overlay(alignment: .topLeading) {
                    Text("№ \(Self.number(stack.number(of: record)))")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(6)
                }
                .overlay(alignment: .center) {
                    if isSelecting {
                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                            .font(.title)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, isChosen ? Color.accentColor : .black.opacity(0.35))
                            .shadow(radius: 2)
                            .offset(y: -20)
                    }
                }
                .opacity(isSelecting && !isChosen ? 0.7 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelecting && isChosen ? .isSelected : [])
        .contextMenu { if !isSelecting { actions(record) } }
    }

    /// Выпуск, который ещё качается: обложка серии полупрозрачно, номер и доля.
    private func pendingIssue(_ chapter: DownloadCenter.PendingChapter, in stack: SeriesStack) -> some View {
        ShelfBookCover(record: stack.cover, model: model)
            .opacity(0.35)
            .overlay(alignment: .topLeading) {
                Text("№ \(chapter.number)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(6)
            }
            .overlay {
                if chapter.failed {
                    Image(systemName: "exclamationmark.arrow.circlepath")
                        .font(.title)
                        .foregroundStyle(.orange)
                } else if let fraction = chapter.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .padding(.horizontal, 14)
                } else {
                    ProgressView()
                }
            }
            .contextMenu {
                if chapter.failed {
                    Button("Повторить", systemImage: "arrow.clockwise") { downloads.retryPendingChapter(chapter.url) }
                }
                Button("Отменить загрузку", systemImage: "xmark", role: .destructive) {
                    downloads.cancelPendingChapter(chapter.url)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(chapter.failed
                ? String(localized: "№ \(chapter.number): не скачалось")
                : String(localized: "№ \(chapter.number): загружается"))
    }

    private func addMenu(_ stack: SeriesStack) -> some View {
        Menu {
            Button("Из файлов…", systemImage: "folder") { isImporting = true }
            if stack.origin != nil {
                Button("Главы на сайте…", systemImage: "globe") { showsSource = true }
            }
            downloadsButton(downloads) { showsDownloads = true }
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("Дозагрузить в серию")
    }

    private func selectionBar(_ stack: SeriesStack) -> some View {
        let chosen = stack.books.filter { selected.contains($0.id) }
        return HStack(spacing: 12) {
            Menu {
                Button("С № по №…", systemImage: "number") { choosingRange = true }
                Button("Все", systemImage: "checkmark.circle") { selected = Set(stack.books.map(\.id)) }
                Button("Непрочитанные", systemImage: "circle.lefthalf.filled") {
                    selected = Set(stack.books.filter { !$0.isFinished }.map(\.id))
                }
                Button("Снять выбор", systemImage: "circle") { selected = [] }
            } label: {
                Label("Выбрать", systemImage: "checklist")
            }
            Spacer()
            Button {
                let records = chosen
                selected = []
                isSelecting = false
                Task { await model.markFinished(records) }
            } label: {
                Label("Прочитано", systemImage: "checkmark.circle")
            }
            .disabled(chosen.isEmpty)
            Button(role: .destructive) { confirmsDelete = true } label: {
                Label("Удалить", systemImage: "trash")
            }
            .disabled(chosen.isEmpty)
        }
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// «12», «10.5».
    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    /// «3, 4, 6» — первые десять, дальше «и ещё N».
    static func list(_ numbers: [Int]) -> String {
        let shown = numbers.prefix(10).map(String.init).joined(separator: ", ")
        return numbers.count > 10 ? String(localized: "\(shown) и ещё \(numbers.count - 10)") : shown
    }
}

/// Обложка в шапке экрана серии — одна картинка, без подписи под ней.
private struct SeriesHeaderCover: View {
    let record: BookRecord
    let model: LibraryViewModel
    @State private var loaded: UIImage?

    var body: some View {
        BookCoverView.Cover(record: record, image: loaded ?? model.coverImage(record.id))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .task(id: record.id) { loaded = await model.loadCover(record) }
    }
}

/// Стопка серии на полке: обложка первого выпуска на двух «подложках», число выпусков,
/// полоса — доля прочитанных (ADR-115).
struct ShelfSeriesCover: View {
    let stack: SeriesStack
    let model: LibraryViewModel
    @State private var loaded: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                ForEach([2, 1], id: \.self) { layer in
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(.secondarySystemFill))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                        .offset(x: CGFloat(layer) * 4, y: CGFloat(layer) * -4)
                }
                BookCoverView.Cover(record: stack.cover, image: loaded ?? model.coverImage(stack.cover.id))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                    .overlay(alignment: .bottom) { progress }
                    .overlay(alignment: .topTrailing) { count }
            }
            .frame(height: 190)
            .frame(maxWidth: .infinity)
            .padding(.trailing, 8)
            .padding(.top, 8)

            Text(stack.name)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(stack.isFinished
                 ? String(localized: "Прочитано всё")
                 : String(localized: "Выпусков: \(stack.books.count), прочитано: \(stack.finishedCount)"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Серия «\(stack.name)»"))
        .task(id: stack.cover.id) {
            loaded = await model.loadCover(stack.cover)
        }
    }

    private var count: some View {
        Text("\(stack.books.count)")
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor, in: Capsule())
            .padding(6)
    }

    @ViewBuilder
    private var progress: some View {
        if stack.finishedCount > 0 {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.ultraThinMaterial)
                    Rectangle()
                        .fill(stack.isFinished ? Color.green : Color.accentColor)
                        .frame(width: proxy.size.width * stack.progression)
                }
            }
            .frame(height: 4)
        }
    }
}

/// «Загрузки…» в меню «+»: центр загрузок, с числом идущих.
@MainActor
func downloadsButton(_ downloads: DownloadCenter, action: @escaping () -> Void) -> some View {
    Button(downloads.activeCount > 0
           ? String(localized: "Загрузки: \(downloads.activeCount)…")
           : String(localized: "Загрузки…"),
           systemImage: "arrow.down.circle", action: action)
}

#endif
