import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI

/// «Вы уснули около 23:40 · На «Глава 5» — книга ушла до «Глава 7»» с «Вернуть» и
/// крестиком (ADR-096). Только содержимое: плашку вокруг рисует читалка — на iPhone
/// капсулой поверх страницы, на Mac — в подвале окна.
public struct SleepReturnControls: View {
    let offer: SleepOffer
    let onReturn: (ReadingLocator) -> Void

    public init(offer: SleepOffer, onReturn: @escaping (ReadingLocator) -> Void) {
        self.offer = offer
        self.onReturn = onReturn
    }

    public var body: some View {
        HStack(spacing: 12) {
            Button {
                onReturn(SleepCenter.shared.accept(offer))
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "moon.zzz")
                    Text("\(SleepOfferText.headline(offer)) · Вернуть")
                        .lineLimit(1)
                }
            }
            .accessibilityLabel(SleepOfferText.headline(offer))
            .accessibilityValue(SleepOfferText.detail(offer))
            .accessibilityHint("Вернуться к месту, где вы ещё слушали")
            .help(SleepOfferText.detail(offer))

            Divider().frame(height: 14)

            Button { SleepCenter.shared.dismiss(offer) } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Не возвращаться")
                .help("Не возвращаться")
        }
    }
}

/// Плашка на полке: под какой книгой уснули, докуда она ушла, «Вернуть» — место
/// откатывается, книга открывается. Утром заодно уточняет время по «Здоровью».
public struct SleepReturnBanner: View {
    let store: LibraryStore
    let insets: EdgeInsets
    let onOpen: (BookRecord) -> Void
    @State private var center = SleepCenter.shared

    public init(store: LibraryStore, insets: EdgeInsets = EdgeInsets(), onOpen: @escaping (BookRecord) -> Void) {
        self.store = store
        self.insets = insets
        self.onOpen = onOpen
    }

    public var body: some View {
        // Стек есть всегда, даже пустой: у пустого `Group` задача не запустилась бы (ADR-083).
        VStack(spacing: 8) {
            ForEach(center.ledger.visible(now: Date()).prefix(2)) { offer in
                card(offer)
            }
        }
        .padding(insets)
        .task { await center.refineFromHealth() }
    }

    private func card(_ offer: SleepOffer) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "moon.zzz.fill")
                .font(.title3)
                .foregroundStyle(.indigo)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(SleepOfferText.shelfHeadline(offer)).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(SleepOfferText.detail(offer)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("Вернуть") { Task { await giveBack(offer) } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityHint("Вернуться к месту, где вы ещё слушали, и открыть книгу")
            Button { center.dismiss(offer) } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Не возвращаться")
        }
        .padding(12)
        .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    /// Место — в библиотеку (открытая книга перейдёт по уведомлению), потом открыть.
    private func giveBack(_ offer: SleepOffer) async {
        let locator = center.accept(offer)
        await store.updateProgress(bookID: offer.subject.bookID, locator: locator)
        if let record = await store.book(id: offer.subject.bookID) { onOpen(record) }
    }
}

/// Настройки «Где я уснул»: включить, чувствительность, пауза, «Здоровье».
public struct SleepSettingsSection: View {
    @State private var enabled = SleepSettings.isEnabled
    @State private var sensitivity = SleepSettings.sensitivity
    @State private var pause = SleepSettings.pauseMode
    @State private var health = SleepSettings.usesHealth

    public init() {}

    public var body: some View {
        Section {
            Toggle("Замечать, что я уснул", isOn: $enabled)
                .onChange(of: enabled) { _, value in SleepSettings.isEnabled = value }
            Picker("Чувствительность", selection: $sensitivity) {
                Text("Осторожно — 25 мин тишины").tag(SleepSensitivity.gentle)
                Text("Обычно — 15 мин").tag(SleepSensitivity.normal)
                Text("Чутко — 10 мин").tag(SleepSensitivity.keen)
            }
            .disabled(!enabled)
            .onChange(of: sensitivity) { _, value in SleepSettings.sensitivity = value }
            Picker("Пауза, когда уснул", selection: $pause) {
                Text("Не ставить").tag(SleepPauseMode.never)
                Text("Если уверены").tag(SleepPauseMode.confident)
                Text("Всегда").tag(SleepPauseMode.always)
            }
            .disabled(!enabled)
            .onChange(of: pause) { _, value in SleepSettings.pauseMode = value }
            if SleepSettings.isHealthAvailable {
                Toggle("Уточнять по сну из «Здоровья»", isOn: $health)
                    .disabled(!enabled)
                    .onChange(of: health) { _, value in
                        guard value else {
                            SleepSettings.usesHealth = false
                            return
                        }
                        Task { if await !SleepSettings.enableHealth() { health = false } }
                    }
            }
        } header: {
            Text("Где я уснул")
        } footer: {
            #if os(iOS)
            Text("Под аудиокнигу, чтение вслух или автолистание: ночью или с таймером сна, если телефон не трогали и он не двигался, книга запоминает, где вы ещё слушали, и утром предлагает вернуться. С часами — по руке и пульсу: на часах «Следить за сном». «Если уверены» — пауза, когда так сказали часы или стоит таймер сна. Данные о сне и пульсе остаются на устройстве.")
            #else
            Text("Под аудиокнигу, чтение вслух или автолистание: ночью или с таймером сна, если клавиатуру и мышь долго не трогали, книга запоминает это место и предлагает вернуться. Датчиков у Mac нет — поэтому плашка честно скажет «без вас», а не «уснули».")
            #endif
        }
    }
}
