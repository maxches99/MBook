import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI

// Тепловая карта книги (ADR-060): полоса по всей книге — цвет участка это темп
// относительно обычного, точки сверху — цитаты и заметки, треугольники снизу —
// где закрывали книгу, просветы — границы глав. Тап выбирает участок; переход
// в книгу — кнопкой под полосой, чтобы промах по тонкой полосе не выбрасывал
// из карточки в читалку.

/// Цвета карты. Две краски на расхождение от обычного темпа: тёплая — медленнее,
/// холодная — быстрее; насыщенность — насколько. Около обычного и «мало данных» —
/// нейтральный серый; непрочитанное — едва заметный. Цвет — по темпу, сглаженному
/// с соседними участками; подпись выбранного участка — его собственный темп.
/// Системные цвета сами подстраиваются под тёмную тему.
enum HeatmapPalette {
    static let slower = Color.orange
    static let faster = Color.teal

    static func color(for cell: BookHeatmap.Cell) -> Color {
        guard cell.isRead else { return Color.secondary.opacity(0.12) }
        guard let relative = cell.smoothedRelativePace ?? cell.relativePace, relative > 0 else { return Color.secondary.opacity(0.32) }
        // Вдвое медленнее или быстрее — полная краска.
        let shift = min(max(log2(relative), -1), 1)
        if abs(shift) < 0.11 { return Color.secondary.opacity(0.45) }
        return (shift < 0 ? slower : faster).opacity(0.35 + 0.65 * abs(shift))
    }
}

/// Полоса карты. Рисуется одним `Canvas`: сто участков — сто вьюх ни к чему.
/// Для VoiceOver поверх — невидимые элементы по главам (или по десяткам процентов).
public struct BookHeatmapBar: View {
    let heatmap: BookHeatmap
    var current: Double?
    @Binding var selection: Int?
    var barHeight: CGFloat
    var onGo: ((Double) -> Void)?

    public init(
        heatmap: BookHeatmap, current: Double? = nil, selection: Binding<Int?>,
        barHeight: CGFloat = 26, onGo: ((Double) -> Void)? = nil
    ) {
        self.heatmap = heatmap
        self.current = current
        _selection = selection
        self.barHeight = barHeight
        self.onGo = onGo
    }

    private let markLane: CGFloat = 8

    public var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in draw(in: &context, size: size) }
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in select(atX: tap.location.x, width: geometry.size.width) })
        }
        .frame(height: barHeight + markLane * 2)
        .accessibilityHidden(true)
        .overlay { accessibilityRegions }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Карта чтения")
    }

    private func select(atX x: CGFloat, width: CGFloat) {
        let count = heatmap.cells.count
        guard width > 0, count > 0 else { return }
        let index = min(max(Int(x / width * CGFloat(count)), 0), count - 1)
        withAnimation(.easeOut(duration: 0.15)) {
            selection = selection == index ? nil : index
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let count = heatmap.cells.count
        guard count > 0, size.width > 0 else { return }
        let bar = CGRect(x: 0, y: markLane, width: size.width, height: barHeight)
        let step = size.width / CGFloat(count)

        // Участки — внутри скруглённой полосы. Соседние одного цвета — одним
        // прямоугольником: краски полупрозрачные, и на стыке каждой пары иначе
        // проступает шов.
        var inside = context
        inside.clip(to: Path(roundedRect: bar, cornerRadius: 5))
        var runStart = 0
        for index in 1...count {
            let color = HeatmapPalette.color(for: heatmap.cells[runStart])
            guard index == count || HeatmapPalette.color(for: heatmap.cells[index]) != color else { continue }
            let from = bar.minX + CGFloat(runStart) * step, to = bar.minX + CGFloat(index) * step
            inside.fill(Path(CGRect(x: from, y: bar.minY, width: to - from, height: bar.height)), with: .color(color))
            runStart = index
        }
        // Границы глав — просветы: фон карточки проступает сквозь полосу.
        inside.blendMode = .destinationOut
        for chapter in heatmap.chapters.dropFirst() {
            let x = bar.minX + CGFloat(chapter.start) * size.width
            inside.fill(Path(CGRect(x: x - 0.75, y: bar.minY, width: 1.5, height: bar.height)), with: .color(.black))
        }

        for cell in heatmap.cells {
            let x = bar.minX + CGFloat(cell.middle) * size.width
            // Цитаты и заметки — точки над полосой.
            if cell.quotes + cell.notes > 0 {
                let radius: CGFloat = cell.quotes + cell.notes > 2 ? 3 : 2.2
                context.fill(Path(ellipseIn: CGRect(x: x - radius, y: markLane / 2 - radius, width: radius * 2, height: radius * 2)),
                             with: .color(.accentColor))
            }
            // Где закрывали книгу — треугольники под полосой.
            if cell.stops > 0 {
                let half: CGFloat = cell.stops > 2 ? 4 : 3
                var triangle = Path()
                triangle.move(to: CGPoint(x: x, y: bar.maxY + 1.5))
                triangle.addLine(to: CGPoint(x: x + half, y: bar.maxY + 1.5 + half * 1.4))
                triangle.addLine(to: CGPoint(x: x - half, y: bar.maxY + 1.5 + half * 1.4))
                triangle.closeSubpath()
                context.fill(triangle, with: .color(.secondary))
            }
        }

        if let current {
            let x = min(max(CGFloat(current) * size.width, 1), size.width - 1)
            context.fill(Path(roundedRect: CGRect(x: x - 1, y: bar.minY - 3, width: 2, height: bar.height + 6), cornerRadius: 1),
                         with: .color(.primary))
        }
        if let selection, heatmap.cells.indices.contains(selection) {
            let rect = CGRect(x: bar.minX + CGFloat(selection) * step, y: bar.minY, width: step, height: bar.height)
                .insetBy(dx: -1.5, dy: -1.5)
            context.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(.primary), lineWidth: 2)
        }
    }

    // MARK: - VoiceOver

    /// Участки для VoiceOver: главы, а без оглавления — десятки процентов.
    private var regions: [HeatmapRegion] {
        if !heatmap.chapters.isEmpty {
            return heatmap.chapters.map { HeatmapRegion(chapter: $0) }
        }
        return stride(from: 0, to: heatmap.cells.count, by: 10).map { first in
            HeatmapRegion(cells: Array(heatmap.cells[first..<min(first + 10, heatmap.cells.count)]))
        }
    }

    private var accessibilityRegions: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                ForEach(regions) { region in
                    Color.clear
                        .frame(width: max(CGFloat(region.end - region.start) * geometry.size.width, 1),
                               height: geometry.size.height)
                        .offset(x: CGFloat(region.start) * geometry.size.width)
                        .accessibilityElement()
                        .accessibilityLabel(region.label)
                        .accessibilityValue(region.value)
                        .accessibilityAddTraits(onGo == nil ? [] : .isButton)
                        .accessibilityHint(onGo == nil ? "" : String(localized: "Открыть книгу на этом месте"))
                        .accessibilityAction { onGo?(region.start) }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Участок для VoiceOver и подписи выбранного места.
struct HeatmapRegion: Identifiable {
    let id: Double
    let title: String?
    let start: Double
    let end: Double
    let seconds: Double
    let relativePace: Double?
    let stops: Int
    let quotes: Int
    let notes: Int
    let rereadSeconds: Double

    init(chapter: BookHeatmap.ChapterSummary) {
        id = chapter.start
        title = chapter.title.isEmpty ? String(localized: "Без названия") : chapter.title
        start = chapter.start
        end = chapter.end
        seconds = chapter.seconds
        relativePace = chapter.relativePace
        stops = chapter.stops
        quotes = chapter.quotes
        notes = chapter.notes
        rereadSeconds = chapter.rereadSeconds
    }

    init(cells: [BookHeatmap.Cell], title: String? = nil) {
        let seconds = cells.reduce(0) { $0 + $1.seconds }
        let characters = cells.reduce(0) { $0 + $1.characters }
        // Темп нескольких участков — по сумме знаков и времени, а не средним процентов;
        // обычный темп восстанавливается из любого участка: темп / относительный.
        let reference = cells.compactMap { cell in cell.pace.flatMap { pace in cell.relativePace.map { pace / $0 } } }.first
        id = cells.first?.start ?? 0
        self.title = title
        start = cells.first?.start ?? 0
        end = cells.last?.end ?? 1
        self.seconds = seconds
        if let reference, seconds >= BookHeatmap.minimumPaceSeconds, characters > 0 {
            relativePace = characters / seconds / reference
        } else {
            relativePace = nil
        }
        stops = cells.reduce(0) { $0 + $1.stops }
        quotes = cells.reduce(0) { $0 + $1.quotes }
        notes = cells.reduce(0) { $0 + $1.notes }
        rereadSeconds = cells.reduce(0) { $0 + $1.rereadSeconds }
    }

    /// «24–25 %».
    var range: String {
        let from = Int((start * 100).rounded())
        let to = max(Int((end * 100).rounded()), from + 1)
        return "\(from)–\(to) %"
    }

    var label: String {
        guard let title else { return range }
        return "\(title), \(range)"
    }

    /// «12 мин, медленнее обычного на 20 %, перечитывали 3 мин, остановок: 2, цитат: 1».
    var value: String {
        var parts: [String] = []
        if seconds > 0 {
            parts.append(ReadingStats.duration(seconds))
            if let pace = BookHeatmap.paceDescription(relativePace) { parts.append(pace) }
        } else {
            parts.append(String(localized: "не читали"))
        }
        if rereadSeconds >= 30 { parts.append(String(localized: "перечитывали \(ReadingStats.duration(rereadSeconds))")) }
        if stops > 0 { parts.append(BookHeatmap.stopsDescription(stops)) }
        if quotes > 0 { parts.append(String(localized: "цитат: \(quotes)")) }
        if notes > 0 { parts.append(String(localized: "заметок: \(notes)")) }
        return parts.joined(separator: ", ")
    }
}

/// Полоса с подписью выбранного участка и легендой. Мини-версия для «Конца книги» —
/// та же панель без списков.
public struct BookHeatmapPanel: View {
    let heatmap: BookHeatmap
    var current: Double?
    var barHeight: CGFloat
    var onGo: ((Double) -> Void)?
    /// Легенда под полосой; мини-версии в «Конце книги» место дороже.
    var showsLegend: Bool
    @State private var selection: Int?

    public init(heatmap: BookHeatmap, current: Double? = nil, barHeight: CGFloat = 26, showsLegend: Bool = true,
                onGo: ((Double) -> Void)? = nil) {
        self.heatmap = heatmap
        self.current = current
        self.barHeight = barHeight
        self.showsLegend = showsLegend
        self.onGo = onGo
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BookHeatmapBar(heatmap: heatmap, current: current, selection: $selection, barHeight: barHeight, onGo: onGo)
            if let selection, heatmap.cells.indices.contains(selection) {
                detail(heatmap.cells[selection])
            } else if showsLegend {
                legend
            }
        }
    }

    private func detail(_ cell: BookHeatmap.Cell) -> some View {
        let region = HeatmapRegion(cells: [cell], title: heatmap.chapter(at: cell.start)?.title)
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(region.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                Text(region.value)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let onGo {
                Button("Перейти") { onGo(cell.start) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var legend: some View {
        HStack(spacing: 12) {
            swatch(HeatmapPalette.slower, String(localized: "медленнее"))
            swatch(HeatmapPalette.faster, String(localized: "быстрее"))
            HStack(spacing: 4) {
                Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                Text("цитаты")
            }
            HStack(spacing: 4) {
                Image(systemName: "arrowtriangle.up.fill").font(.system(size: 7)).foregroundStyle(.secondary)
                Text("закрывали")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Оранжевым — медленнее обычного темпа, бирюзовым — быстрее. Точки — цитаты, треугольники — где закрывали книгу.")
    }

    private func swatch(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 8)
            Text(title)
        }
    }
}

/// Карта и списки — секциями для `List`: карточка книги, статистика книги,
/// вкладка навигатора, боковая панель Mac.
public struct BookHeatmapSections: View {
    let heatmap: BookHeatmap
    var current: Double?
    var onGo: ((Double) -> Void)?

    public init(heatmap: BookHeatmap, current: Double? = nil, onGo: ((Double) -> Void)? = nil) {
        self.heatmap = heatmap
        self.current = current
        self.onGo = onGo
    }

    public var body: some View {
        Section {
            BookHeatmapPanel(heatmap: heatmap, current: current, onGo: onGo)
                .padding(.vertical, 4)
        } header: {
            Text("Карта чтения")
        } footer: {
            Text("Цвет — темп относительно вашего обычного. Нажмите на участок, чтобы увидеть подробности.")
        }

        let slow = heatmap.slowestChapters()
        if slow.count > 1 {
            Section("Самые медленные главы") {
                ForEach(slow) { chapter in
                    row(chapter, target: chapter.start,
                        caption: ReadingStats.duration(chapter.seconds),
                        value: BookHeatmap.paceDescription(chapter.relativePace) ?? "")
                }
            }
        }
        let stops = heatmap.stopChapters()
        if !stops.isEmpty {
            Section("Где чаще всего останавливались") {
                ForEach(stops) { chapter in
                    row(chapter, target: chapter.topStop ?? chapter.start,
                        caption: chapter.returns > 0 ? String(localized: "возвратов: \(chapter.returns)") : nil,
                        value: BookHeatmap.stopsDescription(chapter.stops))
                }
            }
        }
        let quotes = heatmap.quoteChapters()
        if !quotes.isEmpty {
            Section("Больше всего цитат") {
                ForEach(quotes) { chapter in
                    row(chapter, target: chapter.start,
                        caption: chapter.notes > 0 ? String(localized: "заметок: \(chapter.notes)") : nil,
                        value: String(localized: "цитат: \(chapter.quotes)"))
                }
            }
        }
        let reread = heatmap.rereadChapters()
        if !reread.isEmpty {
            Section("Где перечитывали") {
                ForEach(reread) { chapter in
                    row(chapter, target: chapter.start, caption: nil,
                        value: ReadingStats.duration(chapter.rereadSeconds))
                }
            }
        }
    }

    private func row(_ chapter: BookHeatmap.ChapterSummary, target: Double, caption: String?, value: String) -> some View {
        Button {
            onGo?(target)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.title.isEmpty ? String(localized: "Без названия") : chapter.title)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let caption {
                        Text(caption).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Text(value)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onGo == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(onGo == nil ? "" : String(localized: "Открыть книгу на этом месте"))
    }
}

/// Экран статистики одной книги: время, страницы, сессии, темп и карта.
/// Открывается из списка книг в статистике.
public struct BookStatsView: View {
    let store: LibraryStore
    let record: BookRecord?
    let summary: ReadingStats.BookSummary
    /// Открыть книгу на месте карты; nil — переходов нет (книга удалена).
    var onOpen: ((UUID, ReadingLocator) -> Void)?

    @State private var heatmap: BookHeatmap?
    @State private var outline: BookOutline?
    @State private var bookPace: Double?
    @State private var loaded = false

    public init(store: LibraryStore, record: BookRecord?, summary: ReadingStats.BookSummary,
                onOpen: ((UUID, ReadingLocator) -> Void)? = nil) {
        self.store = store
        self.record = record
        self.summary = summary
        self.onOpen = onOpen
    }

    public var body: some View {
        List {
            Section {
                LabeledContent("Время", value: ReadingStats.duration(summary.seconds))
                LabeledContent("Страниц", value: "\(summary.pages)")
                LabeledContent("Сессий", value: "\(summary.sessions)")
                if let bookPace {
                    LabeledContent("Темп", value: String(localized: "\((Int((bookPace * 60 / 50).rounded()) * 50).formatted()) знаков в минуту"))
                }
                if let record {
                    LabeledContent("Прочитано", value: "\(Int((record.progression * 100).rounded())) %")
                }
            }
            if let heatmap {
                BookHeatmapSections(heatmap: heatmap, current: record?.isFinished == true ? nil : record?.progression,
                                    onGo: goAction)
            } else if loaded, record?.contentHash.hasPrefix(PaperBook.hashPrefix) != true {
                // У бумажной книги (ADR-119) карты нет и не будет: места в тексте неизвестны.
                Section {
                    Text("Карта появится, когда книгу почитают в этой версии приложения.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(record?.title ?? String(localized: "Книга удалена"))
        .inlineNavigationTitle()
        .task {
            heatmap = await store.heatmap(for: summary.bookID)
            outline = await store.outline(for: summary.bookID)
            let sessions = await store.readingSessions().filter { $0.bookID == summary.bookID }
            bookPace = ReadingStats.charactersPerSecond(sessions)
            loaded = true
        }
    }

    private var goAction: ((Double) -> Void)? {
        guard let onOpen, let outline, record != nil else { return nil }
        let id = summary.bookID
        return { progression in onOpen(id, outline.locator(at: progression)) }
    }
}

/// Карта открытой книги — вкладка навигатора на iOS и боковой панели на Mac.
/// Считается из сессий на диске, текущей сессии и цитат, какие они сейчас.
public struct ReaderHeatmapList: View {
    let model: ReaderViewModel
    let onGo: (Double) -> Void

    @State private var heatmap: BookHeatmap?
    @State private var loaded = false

    public init(model: ReaderViewModel, onGo: @escaping (Double) -> Void) {
        self.model = model
        self.onGo = onGo
    }

    /// Пересчитать, когда сменилась глава или прибавились цитаты.
    private var refreshKey: String {
        "\(model.position.spineIndex)-\(model.annotations.highlights.count)-\(model.annotations.inks.count)"
    }

    public var body: some View {
        Group {
            if let heatmap, heatmap.hasData {
                List {
                    BookHeatmapSections(heatmap: heatmap, current: model.progression, onGo: onGo)
                }
            } else if loaded {
                ContentUnavailableView(
                    String(localized: "Карты пока нет"),
                    systemImage: "chart.bar.xaxis",
                    description: Text("Почитайте — здесь появится, где книга шла медленнее, где вы останавливались и где цитаты.")
                )
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: refreshKey) {
            heatmap = await model.heatmap()
            loaded = true
        }
    }
}
