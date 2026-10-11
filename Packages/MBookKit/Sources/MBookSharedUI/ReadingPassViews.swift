import MBookLibrary
import SwiftUI

// Прочтения книги и «Я при прошлом чтении» (ADR-099): поповер отметок на полях,
// раздел карточки книги, список прочтений и экран сравнения. Общие для iOS и Mac.

// MARK: - Отметки на полях

/// Что было здесь в прошлый раз: отметки одной строки поля.
public struct PastReadingMarksView: View {
    let title: String?
    let marks: [PastReadingMark]

    public init(title: String?, marks: [PastReadingMark]) {
        self.title = title
        self.marks = marks
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label(title.map { String(localized: "Я при прошлом чтении · \($0)") } ?? String(localized: "Я при прошлом чтении"),
                      systemImage: "square.2.layers.3d")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(marks) { mark in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mark.title)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(mark.caption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Карточка книги

/// Раздел «Прочтения» в карточке книги: прочтения строками, сравнение и «Начать
/// перечитывание», когда нынешнее дочитано. У непрочитанной книги с одним прочтением — пусто.
public struct ReadingPassesSection: View {
    let record: BookRecord
    let store: LibraryStore
    var onChanged: (() -> Void)?
    /// Отдельным листом пустой раздел — строка «не перечитывали», а не пустота.
    var showsEmpty = false

    @State private var summaries: [ReadingPassSummary] = []
    @State private var confirmsReread = false
    @State private var loaded = false

    public init(record: BookRecord, store: LibraryStore, showsEmpty: Bool = false, onChanged: (() -> Void)? = nil) {
        self.record = record
        self.store = store
        self.showsEmpty = showsEmpty
        self.onChanged = onChanged
    }

    private var canReread: Bool { summaries.last?.finishedAt != nil || record.isFinished }

    public var body: some View {
        Group {
            if summaries.count > 1 || (canReread && !record.format.isAudio) {
                Section {
                    if summaries.count > 1 {
                        ForEach(summaries) { summary in ReadingPassRow(summary: summary) }
                        NavigationLink {
                            ReadingPassComparisonView(store: store, bookID: record.id, passCount: summaries.count)
                        } label: {
                            Label("Сравнить прочтения", systemImage: "rectangle.split.2x1")
                        }
                    }
                    if canReread, !record.format.isAudio {
                        Button("Начать перечитывание", systemImage: "arrow.counterclockwise") { confirmsReread = true }
                    }
                } header: {
                    Text("Прочтения")
                } footer: {
                    Text("При перечитывании в книге отдельным слоем видно, что вы выделяли в прошлый раз, где останавливались и где читали быстрее обычного.")
                }
            } else if showsEmpty, loaded {
                Text("Книгу пока не перечитывали — когда дочитаете, её можно начать заново и сравнить прочтения.")
                    .foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("Начать перечитывание?", isPresented: $confirmsReread, titleVisibility: .visible) {
            Button("Начать с начала книги") {
                Task {
                    await store.startRereading(bookID: record.id)
                    await reload()
                    onChanged?()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Отметка «прочитано» и цитаты останутся у прошлого прочтения, место чтения — в начало книги.")
        }
        .task(id: "\(record.id)-\(record.finishedAt?.timeIntervalSince1970 ?? 0)-\(record.readingPasses?.count ?? 0)") { await reload() }
    }

    private func reload() async {
        summaries = await store.readingPassSummaries(bookID: record.id)
        loaded = true
    }
}

/// Строка прочтения: «Прочтение 2 · сейчас», даты, время и цитаты.
struct ReadingPassRow: View {
    let summary: ReadingPassSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(ReadingPasses.title(summary.number)).fontWeight(summary.isCurrent ? .semibold : .regular)
                if summary.isCurrent {
                    Text("сейчас").font(.caption.weight(.medium)).foregroundStyle(.tint)
                }
                Spacer()
                if summary.seconds > 0 {
                    Text(ReadingStats.duration(summary.seconds)).font(.caption).foregroundStyle(.secondary)
                }
            }
            let details = [summary.dates, summary.highlights > 0 ? String(localized: "цитат: \(summary.highlights)") : ""]
                .filter { !$0.isEmpty }
            if !details.isEmpty {
                Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Прочтения книги отдельным листом — на Mac (у книги там нет карточки) и из читалки.
public struct ReadingPassesView: View {
    let record: BookRecord
    let store: LibraryStore
    var onChanged: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, store: LibraryStore, onChanged: (() -> Void)? = nil) {
        self.record = record
        self.store = store
        self.onChanged = onChanged
    }

    public var body: some View {
        NavigationStack {
            List {
                ReadingPassesSection(record: record, store: store, showsEmpty: true, onChanged: onChanged)
            }
            .navigationTitle("Прочтения")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}

// MARK: - Сравнение

/// Два прочтения рядом: время, темп, дни, цитаты тогда и сейчас, общие и разные,
/// участки, где темп изменился сильнее всего, и тепловые карты одна под другой.
public struct ReadingPassComparisonView: View {
    let store: LibraryStore
    let bookID: UUID
    let passCount: Int

    @State private var then: Int
    @State private var now: Int
    @State private var comparison: ReadingPassComparison?
    @State private var loaded = false
    @State private var expanded: Set<String> = []

    /// По умолчанию — прошлое и нынешнее прочтения.
    public init(store: LibraryStore, bookID: UUID, passCount: Int) {
        self.store = store
        self.bookID = bookID
        self.passCount = passCount
        _then = State(initialValue: max(passCount - 2, 0))
        _now = State(initialValue: max(passCount - 1, 0))
    }

    public var body: some View {
        List {
            if passCount > 2 { pickers }
            if let comparison {
                summary(comparison)
                maps(comparison)
                paceChanges(comparison)
                quotes(comparison)
            } else if loaded {
                Text("Сравнивать пока нечего.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Сравнение прочтений")
        .task(id: "\(then)-\(now)") {
            comparison = await store.readingPassComparison(bookID: bookID, then: then, now: now)
            loaded = true
        }
    }

    private var pickers: some View {
        Section {
            Picker("Тогда", selection: $then) {
                ForEach(0..<passCount, id: \.self) { Text(ReadingPasses.title($0 + 1)).tag($0) }
            }
            Picker("Сейчас", selection: $now) {
                ForEach(0..<passCount, id: \.self) { Text(ReadingPasses.title($0 + 1)).tag($0) }
            }
        }
    }

    @ViewBuilder
    private func summary(_ c: ReadingPassComparison) -> some View {
        Section {
            row("", ReadingPasses.title(c.then.number), ReadingPasses.title(c.now.number), bold: true)
            row(String(localized: "Даты"), dates(c.then), dates(c.now))
            row(String(localized: "Время"), duration(c.then), duration(c.now))
            row(String(localized: "Дней с чтением"), count(c.then.readingDays, c.then), count(c.now.readingDays, c.now))
            row(String(localized: "От начала до конца"), span(c.then), span(c.now))
            row(String(localized: "Темп"), ReadingPassComparison.paceText(c.then.pace), ReadingPassComparison.paceText(c.now.pace))
            row(String(localized: "Цитат"), "\(c.then.highlights.count)", "\(c.now.highlights.count)")
            row(String(localized: "Заметок"), "\(c.then.notes)", "\(c.now.notes)")
            row(String(localized: "Прочитано"), reached(c.then), reached(c.now))
        } footer: {
            if c.then.isOutside {
                Text("То прочтение было до MBook: известна только дата.")
            } else if let line = c.paceLine {
                Text(line)
            }
        }
    }

    @ViewBuilder
    private func maps(_ c: ReadingPassComparison) -> some View {
        if c.then.heatmap.hasData || c.now.heatmap.hasData {
            Section {
                if c.then.heatmap.hasData {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Тогда · \(ReadingPasses.title(c.then.number))").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        BookHeatmapPanel(heatmap: c.then.heatmap, barHeight: 18, showsLegend: false)
                    }
                    .padding(.vertical, 2)
                }
                if c.now.heatmap.hasData {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Сейчас · \(ReadingPasses.title(c.now.number))").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        BookHeatmapPanel(heatmap: c.now.heatmap, barHeight: 18, showsLegend: false)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Карты чтения")
            } footer: {
                Text("Цвет — темп относительно вашего обычного: тёплый — медленнее, холодный — быстрее.")
            }
        }
    }

    @ViewBuilder
    private func paceChanges(_ c: ReadingPassComparison) -> some View {
        if !c.paceChanges.isEmpty {
            Section("Где темп изменился сильнее всего") {
                ForEach(c.paceChanges) { change in
                    HStack {
                        Text(change.title.isEmpty ? String(localized: "Без названия") : change.title).lineLimit(2)
                        Spacer(minLength: 8)
                        Text(change.text)
                            .font(.caption)
                            .foregroundStyle(change.ratio >= 1 ? HeatmapPalette.faster : HeatmapPalette.slower)
                            .multilineTextAlignment(.trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder
    private func quotes(_ c: ReadingPassComparison) -> some View {
        quoteSection(key: "common", title: String(localized: "Выделили оба раза: \(c.common.count)"), quotes: c.common.map(\.now))
        quoteSection(key: "then", title: String(localized: "Только тогда: \(c.onlyThen.count)"), quotes: c.onlyThen)
        quoteSection(key: "now", title: String(localized: "Только сейчас: \(c.onlyNow.count)"), quotes: c.onlyNow)
    }

    @ViewBuilder
    private func quoteSection(key: String, title: String, quotes: [Highlight]) -> some View {
        if !quotes.isEmpty {
            Section(title) {
                let shown = expanded.contains(key) ? quotes : Array(quotes.prefix(5))
                ForEach(shown) { quote in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("«\(quote.text)»").font(.callout).lineLimit(expanded.contains(key) ? nil : 4)
                        if let note = quote.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if quotes.count > shown.count {
                    Button("Показать все") { expanded.insert(key) }
                }
            }
        }
    }

    private func row(_ title: String, _ then: String, _ now: String, bold: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Text(then).frame(maxWidth: .infinity, alignment: .trailing)
            Text(now).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(bold ? .callout.weight(.semibold) : .callout)
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    private func dates(_ side: ReadingPassComparison.Side) -> String {
        let day = Date.FormatStyle.dateTime.month(.abbreviated).year()
        if let start = side.startedAt { return start.formatted(day) }
        return side.finishedAt.map { $0.formatted(day) } ?? "—"
    }

    private func duration(_ side: ReadingPassComparison.Side) -> String {
        side.seconds > 0 ? ReadingStats.duration(side.seconds) : "—"
    }

    private func count(_ value: Int, _ side: ReadingPassComparison.Side) -> String {
        side.sessions > 0 ? "\(value)" : "—"
    }

    private func span(_ side: ReadingPassComparison.Side) -> String {
        side.calendarDays.map { String(localized: "\($0) дн.") } ?? "—"
    }

    private func reached(_ side: ReadingPassComparison.Side) -> String {
        side.finishedAt != nil ? String(localized: "до конца") : side.reached.formatted(.percent.precision(.fractionLength(0)))
    }
}
