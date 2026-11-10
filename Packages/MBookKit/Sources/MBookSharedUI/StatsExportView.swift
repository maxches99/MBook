import MBookDomain
import MBookLibrary
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Экспорт статистики (ADR-094): период, файлы, вид CSV; готовые файлы — в лист
/// «Поделиться», на Mac — ещё и в выбранную папку.
public struct StatsExportView: View {
    let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    enum PeriodKind: String, CaseIterable, Identifiable {
        case all, year, month, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: String(localized: "Всё время")
            case .year: String(localized: "Год")
            case .month: String(localized: "Месяц")
            case .custom: String(localized: "Свой период")
            }
        }
    }

    @State private var kind: PeriodKind = .year
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var month = Calendar.current.component(.month, from: Date())
    @State private var from = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var through = Date()
    @State private var files: Set<StatsExport.File> = [.sessions, .days, .books, .json]
    @State private var semicolon = Locale.current.decimalSeparator == ","
    @State private var byteOrderMark = true
    @State private var years: [Int] = [Calendar.current.component(.year, from: Date())]
    @State private var urls: [URL] = []
    @State private var isWorking = false
    @State private var failure: String?
    @State private var savedTo: String?

    private var period: StatsExportPeriod {
        switch kind {
        case .all: .all
        case .year: .year(year)
        case .month: .month(year: year, month: month)
        case .custom: .custom(from: from, through: through)
        }
    }

    private var format: CSVFormat { CSVFormat(delimiter: semicolon ? ";" : ",", byteOrderMark: byteOrderMark) }

    public var body: some View {
        Form {
            Section("Период") {
                Picker("Период", selection: $kind) {
                    ForEach(PeriodKind.allCases) { Text($0.title).tag($0) }
                }
                if kind == .year || kind == .month {
                    Picker("Год", selection: $year) {
                        ForEach(years, id: \.self) { Text(String($0)).tag($0) }
                    }
                }
                if kind == .month {
                    Picker("Месяц", selection: $month) {
                        ForEach(1...12, id: \.self) { number in
                            Text(Calendar.current.standaloneMonthSymbols[number - 1].capitalized(with: .current)).tag(number)
                        }
                    }
                }
                if kind == .custom {
                    DatePicker("С", selection: $from, displayedComponents: .date)
                    DatePicker("По", selection: $through, displayedComponents: .date)
                }
            }
            Section {
                ForEach(StatsExport.File.allCases) { file in
                    Toggle(isOn: binding(file)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(file))
                            Text(Self.caption(file)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Файлы")
            } footer: {
                Text("Библиотека для Goodreads выгружается целиком, без периода: её принимает Goodreads, StoryGraph и импорт истории в MBook на другом устройстве.")
            }
            Section {
                Picker("Разделитель", selection: $semicolon) {
                    Text("Запятая").tag(false)
                    Text("Точка с запятой").tag(true)
                }
                Toggle("UTF-8 с BOM для Excel", isOn: $byteOrderMark)
            } header: {
                Text("CSV")
            } footer: {
                Text("Русский Excel ждёт точку с запятой и дроби через запятую. BOM нужен, чтобы Excel узнал UTF-8, — другим программам он не мешает.")
            }
            Section {
                Button {
                    Task { await prepare() }
                } label: {
                    HStack {
                        Text(urls.isEmpty ? String(localized: "Подготовить файлы") : String(localized: "Подготовить заново"))
                        if isWorking { Spacer(); ProgressView() }
                    }
                }
                .disabled(files.isEmpty || isWorking)
                if !urls.isEmpty {
                    ShareLink(items: urls) {
                        Label("Поделиться (\(urls.count))", systemImage: "square.and.arrow.up")
                    }
                    #if os(macOS)
                    Button {
                        saveToFolder()
                    } label: {
                        Label("Сохранить в папку…", systemImage: "folder")
                    }
                    #endif
                }
                if let savedTo {
                    Text("Сохранено в «\(savedTo)»").font(.caption).foregroundStyle(.secondary)
                }
                if let failure {
                    Text(failure).font(.caption).foregroundStyle(.red)
                }
            } footer: {
                Text("Время — в минутах активного чтения, страницы — условные: 1800 знаков. Даты — ISO 8601 с часовым поясом устройства; сессия через полночь в таблице дней делится между днями.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Экспорт статистики")
        .inlineNavigationTitle()
        .task {
            let sessions = await store.readingSessions()
            let history = await store.readingHistory()
            years = YearRecap.years(sessions: sessions, history: history, paper: await store.paperBooks()).reversed()
        }
        .onChange(of: period) { urls = []; savedTo = nil }
        .onChange(of: files) { urls = []; savedTo = nil }
        .onChange(of: format) { urls = []; savedTo = nil }
    }

    private func binding(_ file: StatsExport.File) -> Binding<Bool> {
        Binding {
            files.contains(file)
        } set: { on in
            if on { files.insert(file) } else { files.remove(file) }
        }
    }

    static func title(_ file: StatsExport.File) -> String {
        switch file {
        case .sessions: String(localized: "Сессии (CSV)")
        case .days: String(localized: "По дням (CSV)")
        case .books: String(localized: "По книгам (CSV)")
        case .json: String(localized: "Всё вместе (JSON)")
        case .goodreads: String(localized: "Библиотека для Goodreads (CSV)")
        }
    }

    static func caption(_ file: StatsExport.File) -> String {
        switch file {
        case .sessions: String(localized: "Начало и конец, книга, вид чтения, минуты, знаки, страницы, проценты")
        case .days: String(localized: "Минуты чтения и прослушивания, книги, цитаты, запись дневника")
        case .books: String(localized: "Статус, даты, оценка, отзыв, время за период")
        case .json: String(localized: "Сессии, дни, книги и дневник — по схеме mbook.reading-stats v1")
        case .goodreads: String(localized: "Прочитано, читаю, хочу прочитать — с оценками и отзывами")
        }
    }

    private func prepare() async {
        isWorking = true
        failure = nil
        savedTo = nil
        defer { isWorking = false }
        let books = await store.books()
        var annotations: [UUID: BookAnnotations] = [:]
        for book in books { annotations[book.id] = await store.annotations(for: book.id) }
        let input = StatsExport.Input(
            books: books, sessions: await store.readingSessions(), history: await store.readingHistory(),
            wishlist: await store.wishlist(), annotations: annotations, notes: await store.dayNotes(),
            paper: await store.paperBooks(), deviceName: SyncController.deviceName
        )
        let stamp = ReadingDiary.key(for: Date())
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MBook-статистика-\(stamp)-\(UUID().uuidString.prefix(4))", isDirectory: true)
        let files = files, period = period, format = format
        do {
            urls = try await Task.detached {
                try StatsExport.write(files, input: input, period: period, format: format, to: directory)
            }.value
        } catch {
            failure = error.localizedDescription
        }
    }

    #if os(macOS)
    private func saveToFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Сохранить")
        panel.message = String(localized: "Куда сохранить файлы статистики")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            // Прежние выгрузки в папке не затираются: новый файл — с номером.
            for url in urls {
                let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
                var target = folder.appendingPathComponent(url.lastPathComponent)
                var number = 2
                while FileManager.default.fileExists(atPath: target.path) {
                    target = folder.appendingPathComponent("\(base) \(number)").appendingPathExtension(ext)
                    number += 1
                }
                try FileManager.default.copyItem(at: url, to: target)
            }
            savedTo = folder.lastPathComponent
        } catch {
            failure = error.localizedDescription
        }
    }
    #endif
}
