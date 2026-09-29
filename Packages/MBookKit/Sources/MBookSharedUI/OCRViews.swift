import MBookDomain
import MBookLibrary
import MBookOCR
import SwiftUI

/// Распознавание текста у сканов PDF и DjVu в карточке книги (ADR-062): сколько страниц
/// без текста, ход работы, «Распознать», «Остановить», «Продолжить». У книг с текстовым
/// слоем и у других форматов блока нет.
public struct OCRBookSection: View {
    let record: BookRecord
    private let center = OCRCenter.shared

    public init(record: BookRecord) {
        self.record = record
    }

    public var body: some View {
        Group {
            if ScanSources.supports(record.format) {
                content
            }
        }
        .task(id: record.id) { center.inspect(record) }
    }

    @ViewBuilder
    private var content: some View {
        let state = center.state(for: record.id)
        switch state {
        case .unknown, .notNeeded:
            EmptyView()
        case .available(let pages):
            Section {
                Button("Распознать текст", systemImage: "text.viewfinder") { center.start(record) }
            } header: {
                Text("Текст на страницах")
            } footer: {
                Text("В файле нет текста на страницах: \(pages). Распознавание идёт на устройстве, пока приложение открыто, и открывает поиск, цитаты, словарь и чтение вслух.")
            }
        case .queued:
            Section("Текст на страницах") {
                HStack {
                    Label("В очереди", systemImage: "clock")
                    Spacer()
                    Button("Остановить") { center.pause(bookID: record.id) }
                }
            }
        case .running(let progress):
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: state.fraction ?? 0)
                    Text("Распознано \(progress.done) из \(progress.total) страниц")
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                Button("Остановить", systemImage: "pause") { center.pause(bookID: record.id) }
            } header: {
                Text("Текст на страницах")
            } footer: {
                Text("Уже распознанное ищется и читается сразу. Свернули приложение — распознавание встанет и продолжится, когда вернётесь.")
            }
        case .paused(let progress, let reason):
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: state.fraction ?? 0)
                    Text("Распознано \(progress.done) из \(progress.total) страниц")
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                Button("Продолжить", systemImage: "play") { center.start(record) }
            } header: {
                Text("Текст на страницах")
            } footer: {
                switch reason {
                case .background: Text("Остановлено, пока приложение было свёрнуто.")
                case .resources: Text("Остановлено: устройству не хватило памяти или оно нагрелось. Продолжится само, когда полегчает.")
                case .user: Text("Остановлено. Распознанное сохранено — «Продолжить» начнёт с того же места.")
                }
            }
        case .done(let pages, let failed):
            Section {
                Label("Текст распознан: \(pages) стр.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if failed > 0 {
                    Button("Повторить для \(failed) стр.", systemImage: "arrow.clockwise") { center.start(record) }
                }
            } header: {
                Text("Текст на страницах")
            } footer: {
                if failed > 0 { Text("Не распознались страниц: \(failed).") }
            }
        case .failed(let message):
            Section("Текст на страницах") {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("Повторить", systemImage: "arrow.clockwise") { center.start(record) }
            }
        }
    }
}

/// Настройки распознавания: автоматический режим и кэш на диске.
public struct OCRSettingsSection: View {
    private let center = OCRCenter.shared
    @State private var cacheSize = 0

    public init() {}

    public var body: some View {
        Section {
            Toggle("Распознавать сканы сами", isOn: Binding(get: { center.autoRecognize }, set: { center.autoRecognize = $0 }))
            LabeledContent("Распознанный текст на диске", value: ByteCountFormatter.string(fromByteCount: Int64(cacheSize), countStyle: .file))
            Button("Стереть распознанный текст", role: .destructive) {
                center.clearCache()
                cacheSize = OCRPageStore.shared.size()
            }
            .disabled(cacheSize == 0)
        } header: {
            Text("Распознавание сканов")
        } footer: {
            Text("Сканы PDF и DjVu без текстового слоя распознаются на устройстве (Vision) — только пока приложение открыто. Работа тяжёлая для батареи, поэтому по умолчанию запускается кнопкой в карточке книги.")
        }
        .task { cacheSize = OCRPageStore.shared.size() }
    }
}

/// Меню распознавания в просмотрщике скана: начать, остановить, продолжить.
/// Нет у книг, где распознавать нечего (у страниц свой текстовый слой).
public struct OCRReaderMenu: View {
    let record: BookRecord
    private let center = OCRCenter.shared

    public init(record: BookRecord) {
        self.record = record
    }

    public var body: some View {
        let state = center.state(for: record.id)
        Group {
            switch state {
            case .available:
                Button("Распознать текст", systemImage: "text.viewfinder") { center.start(record) }
            case .queued, .running:
                Button("Остановить распознавание", systemImage: "pause") { center.pause(bookID: record.id) }
            case .paused:
                Button("Продолжить распознавание", systemImage: "play") { center.start(record) }
            case .failed:
                Button("Повторить распознавание", systemImage: "arrow.clockwise") { center.start(record) }
            case .done(_, let failed) where failed > 0:
                Button("Повторить для страниц без текста", systemImage: "arrow.clockwise") { center.start(record) }
            default:
                EmptyView()
            }
        }
        .task(id: record.id) { center.inspect(record) }
    }
}

/// Ход распознавания одной строкой для нижней плашки просмотрщика; пусто, когда идти нечему.
public struct OCRProgressChip: View {
    let record: BookRecord
    private let center = OCRCenter.shared

    public init(record: BookRecord) {
        self.record = record
    }

    public var body: some View {
        switch center.state(for: record.id) {
        case .running(let progress):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Текст: \(progress.done) из \(progress.total)").monospacedDigit()
            }
        case .queued:
            Label("Текст: в очереди", systemImage: "clock")
        case .paused(let progress, _):
            Label("Текст: \(progress.done) из \(progress.total)", systemImage: "pause").monospacedDigit()
        default:
            EmptyView()
        }
    }
}
