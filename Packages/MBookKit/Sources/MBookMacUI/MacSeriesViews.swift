#if os(macOS)
import AppKit
import MBookLibrary
import MBookSharedUI
import SwiftUI

/// Стопка серии на полке Mac: обложка первого выпуска на подложках, число выпусков,
/// полоса — доля прочитанных (ADR-115).
struct MacSeriesCover: View {
    let stack: SeriesStack
    let model: MacLibraryModel
    @State private var loaded: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                ForEach([2, 1], id: \.self) { layer in
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.18))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
                        .offset(x: CGFloat(layer) * 4, y: CGFloat(layer) * -4)
                }
                MacCoverView(record: stack.cover, image: loaded ?? model.coverImage(stack.cover.id), selected: false)
                    .frame(height: 210)
                    .clipped()
                    .overlay(alignment: .topTrailing) {
                        Text("\(stack.books.count)")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor, in: Capsule())
                            .padding(6)
                    }
                    .overlay(alignment: .bottom) {
                        if stack.finishedCount > 0 {
                            GeometryReader { proxy in
                                Rectangle().fill(stack.isFinished ? Color.green : Color.accentColor)
                                    .frame(width: proxy.size.width * stack.progression)
                            }
                            .frame(height: 4)
                        }
                    }
            }
            .frame(height: 210)
            .padding(.trailing, 8)
            .padding(.top, 8)
            Text(stack.name).font(.callout.weight(.medium)).lineLimit(2)
            Text(stack.isFinished
                 ? String(localized: "Прочитано всё")
                 : String(localized: "Выпусков: \(stack.books.count), прочитано: \(stack.finishedCount)"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .help(String(localized: "Серия «\(stack.name)»: выпусков — \(stack.books.count)"))
        .task(id: stack.cover.id) { loaded = await model.loadCover(stack.cover) }
    }
}

/// Полоса над выпусками открытой серии (ADR-115): продолжить, дозагрузить из файлов
/// или с сайта, выбрать с № по № и отметить прочитанными или удалить.
struct MacSeriesBar: View {
    let stack: SeriesStack
    let model: MacLibraryModel
    let downloads: DownloadCenter?
    @Binding var selection: Set<UUID>
    let open: (BookRecord) -> Void

    @State private var isImporting = false
    @State private var showsSource = false
    @State private var choosingRange = false
    @State private var confirmsDelete = false

    private var chosen: [BookRecord] { stack.books.filter { selection.contains($0.id) } }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Выпусков: \(stack.books.count), прочитано: \(stack.finishedCount)")
                    .font(.callout)
                if !stack.missingNumbers.isEmpty {
                    Text("Не хватает: \(Self.list(stack.missingNumbers))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            if let next = stack.next {
                Button("Продолжить: № \(Self.number(stack.number(of: next)))") { open(next) }
                    .buttonStyle(.borderedProminent)
            }
            Menu("Дозагрузить") {
                Button("Из файлов…") { isImporting = true }
                if stack.origin != nil, downloads != nil {
                    Button("Главы на сайте…") { showsSource = true }
                }
            }
            .fixedSize()
            Button("С № по №…") { choosingRange = true }
                .help("Выбрать выпуски по номерам: 1-10, 5-10, 1, 3, 7-9")
            if !chosen.isEmpty {
                Button("Прочитано (\(chosen.count))") {
                    let records = chosen
                    selection = []
                    Task { await model.markFinished(records) }
                }
                Button("Удалить (\(chosen.count))…", role: .destructive) { confirmsDelete = true }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .fileImporter(isPresented: $isImporting, allowedContentTypes: BookFileTypes.importTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await model.importBooks(urls, intoSeries: stack.name) }
            }
        }
        .sheet(isPresented: $choosingRange) {
            IssueRangeSheet(
                numbers: stack.books.map(stack.number(of:)),
                skippable: stack.books.map(\.isFinished),
                skipTitle: "Пропустить прочитанные"
            ) { range, skipFinished in
                selection = Set(stack.books(in: range).filter { !(skipFinished && $0.isFinished) }.map(\.id))
            }
            .frame(minWidth: 380, minHeight: 320)
        }
        .sheet(isPresented: $showsSource) {
            if let origin = stack.origin, let downloads {
                NavigationStack {
                    RuleSeriesOriginView(origin: origin, title: stack.name, downloads: downloads)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { showsSource = false } }
                        }
                }
                .frame(minWidth: 520, minHeight: 600)
            }
        }
        .confirmationDialog(
            String(localized: "Удалить выпуски: \(chosen.count)?"),
            isPresented: $confirmsDelete, titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                let records = chosen
                selection = []
                Task { await model.delete(records) }
            }
        } message: {
            Text("Файлы, место чтения и заметки этих выпусков удалятся с компьютера.")
        }
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    static func list(_ numbers: [Int]) -> String {
        let shown = numbers.prefix(10).map(String.init).joined(separator: ", ")
        return numbers.count > 10 ? String(localized: "\(shown) и ещё \(numbers.count - 10)") : shown
    }
}
#endif
