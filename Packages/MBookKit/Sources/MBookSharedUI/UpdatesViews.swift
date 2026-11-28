import MBookLibrary
import MBookUpdates
import SwiftUI

/// Над полкой: вышли новые версии книг — обновить или отложить; в сериях
/// источников по правилам, за которыми вы следите, — новые главы (ADR-075).
public struct UpdatesBanner: View {
    private func download(_ id: UUID, _ updates: UpdateCenter) {
        fetching.insert(id)
        error = nil
        Task {
            do { try await updates.downloadNewChapters(series: id) } catch { self.error = error.localizedDescription }
            fetching.remove(id)
        }
    }

    private func downloadAll(_ updates: UpdateCenter) {
        let ids = updates.seriesSubscriptions.filter { !$0.newChapters.isEmpty }.map(\.id)
        fetching.formUnion(ids)
        error = nil
        Task {
            let failures = await updates.downloadAllNewChapters()
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
            fetching.subtract(ids)
        }
    }

    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    let onApplied: () -> Void
    @State private var applying: UUID?
    @State private var error: String?
    /// Серии, главы которых сейчас ставятся в очередь («Догрузить»).
    @State private var fetching: Set<UUID> = []

    public init(onApplied: @escaping () -> Void) {
        self.onApplied = onApplied
    }

    public var body: some View {
        if let updates, !updates.bookUpdates.isEmpty || updates.newChapterCount > 0 {
            VStack(alignment: .leading, spacing: 8) {
                let withChapters = updates.seriesSubscriptions.filter { !$0.newChapters.isEmpty }
                HStack {
                    Label("Вышли обновления", systemImage: "arrow.down.circle").font(.subheadline.weight(.semibold))
                    Spacer()
                    if withChapters.count > 1, updates.canDownloadChapters {
                        Button("Догрузить всё") { downloadAll(updates) }
                            .buttonStyle(.borderless)
                            .disabled(!fetching.isEmpty)
                    }
                }
                ForEach(withChapters) { subscription in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(subscription.title).lineLimit(1)
                            Text("+\(subscription.newChapters.count) · \(subscription.newChapters.map(\.title).joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if fetching.contains(subscription.id) {
                            ProgressView()
                        } else {
                            Button("Позже") { Task { await updates.markSeen(series: subscription.id) } }
                                .buttonStyle(.borderless)
                                .help("Отметить просмотренным; серия — в «Каталоги → Серии»")
                            if updates.canDownloadChapters {
                                Button("Догрузить") { download(subscription.id, updates) }
                                    .buttonStyle(.borderedProminent)
                                    .help("Новые главы — в очередь на полку")
                            }
                        }
                    }
                }
                ForEach(updates.bookUpdates.values.sorted { $0.title < $1.title }) { update in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(update.title).lineLimit(1)
                            Text(updates.summary(for: update)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        if applying == update.bookID {
                            ProgressView()
                        } else {
                            Button("Позже") { updates.dismiss(update.bookID) }.buttonStyle(.borderless)
                            Button("Обновить") {
                                applying = update.bookID
                                Task {
                                    do { try await updates.apply(update.bookID) } catch { self.error = error.localizedDescription }
                                    applying = nil
                                    onApplied()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            .padding(14)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Раздел настроек «Обновления».
public struct UpdatesSettingsSection: View {
    @Bindable var updates: UpdateCenter

    public init(updates: UpdateCenter) {
        self.updates = updates
    }

    public var body: some View {
        Section {
            Toggle("Проверять обновления", isOn: Binding(get: { updates.isEnabled }, set: { updates.isEnabled = $0 }))
            HStack {
                if updates.isChecking {
                    ProgressView().controlSize(.small)
                    Text("Проверяю…").foregroundStyle(.secondary)
                } else if let last = updates.lastCheck {
                    Text("Проверено \(last.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Проверить сейчас") { Task { await updates.check(force: true) } }
                    .disabled(updates.isChecking)
            }
            ForEach(updates.seriesSubscriptions) { subscription in
                HStack {
                    Label(subscription.title, systemImage: "photo.stack")
                    Spacer()
                    if !subscription.newChapters.isEmpty {
                        Text("+\(subscription.newChapters.count)").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                    }
                    Button { Task { await updates.unsubscribeSeries(subscription.id) } } label: { Image(systemName: "bell.slash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Не следить за «\(subscription.title)»")
                }
            }
            ForEach(updates.subscriptions) { subscription in
                HStack {
                    Label(subscription.title, systemImage: "bell")
                    Spacer()
                    if !subscription.newEntries.isEmpty {
                        Text("+\(subscription.newEntries.count)").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                    }
                    Button { Task { await updates.unsubscribe(subscription.id) } } label: { Image(systemName: "bell.slash") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Отписаться от «\(subscription.title)»")
                }
            }
        } header: {
            Text("Обновления")
        } footer: {
            Text("Книги, добавленные по ссылке, проверяются по своему адресу — если их допишут, MBook предложит новую версию, а место чтения и цитаты останутся. Колокольчик в разделе каталога — подписка на новые книги в нём, на странице серии источника комиксов — на новые главы. Проверка — не чаще раза в 6 часов, исправность источников комиксов — раз в сутки.")
        }
    }
}
