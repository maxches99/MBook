import MBookLibrary
import SwiftUI

/// «Подборка дня»: несколько старых цитат из разных книг. Открыть в книге,
/// поделиться карточкой, показывать реже или больше не показывать.
public struct QuoteDigestView: View {
    let store: LibraryStore
    var isEmbedded = false
    let onOpen: ((QuoteDigestService.Item) -> Void)?
    @State private var items: [QuoteDigestService.Item] = []
    @State private var frequencies: [UUID: QuoteDigest.Frequency] = [:]
    @State private var loaded = false
    @State private var card: QuoteDigestService.Item?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, isEmbedded: Bool = false, onOpen: ((QuoteDigestService.Item) -> Void)? = nil) {
        self.store = store
        self.isEmbedded = isEmbedded
        self.onOpen = onOpen
    }

    public var body: some View {
        NavigationStack {
            List {
                if loaded, items.isEmpty {
                    ContentUnavailableView(
                        String(localized: "Подборка пуста"),
                        systemImage: "quote.bubble",
                        description: Text("Сюда каждый день попадают несколько ваших цитат из разных книг — те, что давно не попадались на глаза. Выделите в книге что-нибудь стоящее.")
                    )
                    .listRowBackground(Color.clear)
                }
                ForEach(items) { item in
                    Section { row(item) }
                }
                // Вопросы активного чтения на сегодня (ADR-110).
                ComprehensionReviewLink(store: store)
                Section {
                    NavigationLink {
                        QuoteTagsView(store: store, onOpen: onOpen.map { open in
                            { item in
                                if !isEmbedded { dismiss() }
                                open(item)
                            }
                        })
                    } label: {
                        Label("Цитаты по тегам", systemImage: "tag")
                    }
                }
                Section {
                    QuoteDigestSettingsSection(store: store) { Task { await load() } }
                } footer: {
                    Text("Отмеченные цветом, заметкой или тегом попадаются чаще. Показанная цитата вернётся через неделю, потом через две, месяц и дальше.")
                }
            }
            .navigationTitle("Подборка дня")
            .inlineNavigationTitle()
            .toolbar {
                if !isEmbedded {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
                }
            }
        }
        .task { await load() }
        .sheet(item: $card) { item in
            QuoteCardSheet(text: item.highlight.text, title: item.book.title, author: item.book.authorLine, fontFamily: "Georgia")
        }
    }

    private func load() async {
        items = await QuoteDigestService.today(store)
        frequencies = Dictionary(uniqueKeysWithValues: items.map { ($0.id, QuoteDigestService.frequency(of: $0.id)) })
        loaded = true
        await WidgetPublisher.publish(store)
    }

    private func row(_ item: QuoteDigestService.Item) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(item.highlight.color.digestColor).frame(width: 3)
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.highlight.text).font(.system(.body, design: .serif))
                    if let note = item.highlight.note {
                        Text(note).font(.callout).foregroundStyle(.secondary)
                    }
                    TagLine(item.highlight.tags)
                    Text(item.book.authorLine.isEmpty ? item.book.title : "\(item.book.title) · \(item.book.authorLine)")
                        .font(.caption).foregroundStyle(.secondary)
                    if frequencies[item.id] == .less {
                        Label("Будет попадаться реже", systemImage: "tortoise").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            HStack(spacing: 16) {
                if let onOpen {
                    Button("Открыть в книге", systemImage: "book") {
                        if !isEmbedded { dismiss() }
                        onOpen(item)
                    }
                }
                Button("Карточкой", systemImage: "photo.on.rectangle") { card = item }
                Spacer()
                Menu {
                    if frequencies[item.id] == .less {
                        Button("Показывать как обычно", systemImage: "arrow.uturn.backward") { setFrequency(.normal, item) }
                    } else {
                        Button("Реже показывать", systemImage: "tortoise") { setFrequency(.less, item) }
                    }
                    Button("Больше не показывать", systemImage: "eye.slash", role: .destructive) { setFrequency(.never, item) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .fixedSize()
                .accessibilityLabel("Как часто показывать")
            }
            .buttonStyle(.borderless)
            .labelStyle(.titleOnly)
            .lineLimit(1)
            .font(.callout)
        }
        .padding(.vertical, 4)
    }

    private func setFrequency(_ frequency: QuoteDigest.Frequency, _ item: QuoteDigestService.Item) {
        QuoteDigestService.setFrequency(frequency, for: item.id)
        frequencies[item.id] = frequency
        if frequency == .never { withAnimation { items.removeAll { $0.id == item.id } } }
        let store = store
        Task { await WidgetPublisher.publish(store) }
    }
}

/// Уведомление о подборке: включить и время. На экране подборки и в настройках.
public struct QuoteDigestSettingsSection: View {
    let store: LibraryStore
    /// Сменили теги подборки — экрану подборки пора её перечитать.
    var onTagsChange: (() -> Void)?
    @State private var enabled = QuoteDigestNotifier.isEnabled
    @State private var time = QuoteDigestSettingsSection.date(minutes: QuoteDigestNotifier.minutes)
    @State private var denied = false

    public init(store: LibraryStore, onTagsChange: (() -> Void)? = nil) {
        self.store = store
        self.onTagsChange = onTagsChange
    }

    public var body: some View {
        DigestTagsPicker(store: store, onChange: onTagsChange)
        Toggle("Напоминать о подборке", isOn: $enabled)
            .onChange(of: enabled) { _, value in
                Task {
                    if value, !(await QuoteDigestNotifier.requestPermission()) {
                        denied = true
                        enabled = false
                        return
                    }
                    QuoteDigestNotifier.isEnabled = value
                    await WidgetPublisher.publish(store)
                }
            }
        if enabled {
            DatePicker("Время", selection: $time, displayedComponents: .hourAndMinute)
                .onChange(of: time) { _, value in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: value)
                    QuoteDigestNotifier.minutes = (parts.hour ?? 9) * 60 + (parts.minute ?? 0)
                    Task { await WidgetPublisher.publish(store) }
                }
        }
        if denied {
            Text("Уведомления для MBook выключены в настройках системы.").font(.caption).foregroundStyle(.secondary)
        }
    }

    static func date(minutes: Int) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }
}

extension HighlightColor {
    var digestColor: Color {
        switch self {
        case .yellow: Color(red: 1.0, green: 0.78, blue: 0.1)
        case .green: Color(red: 0.3, green: 0.75, blue: 0.35)
        case .blue: Color(red: 0.3, green: 0.55, blue: 1.0)
        case .pink: Color(red: 1.0, green: 0.4, blue: 0.6)
        }
    }
}
