import MBookDomain
import MBookLibrary
import MBookUpdates
import SwiftUI

/// «Новое для вас» (ADR-116): что нашлось, чего ждём в циклах и за кем следим.
/// На iPhone — лист, на iPad и Mac — раздел боковой панели.
public struct NewReleasesView: View {
    @Bindable var center: NewReleasesCenter
    let isEmbedded: Bool
    @Environment(\.dismiss) private var dismiss

    public init(center: NewReleasesCenter, isEmbedded: Bool = false) {
        self.center = center
        self.isEmbedded = isEmbedded
    }

    public var body: some View {
        List {
            NewReleasesStatusSection(center: center)
            findingsSection
            NewReleasesWaitingSection(center: center)
            NewReleasesTrackedSection(center: center)
        }
        .navigationTitle("Новое для вас")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await center.check(force: true) }
                } label: {
                    Label("Проверить сейчас", systemImage: "arrow.clockwise")
                }
                .disabled(center.isChecking || !center.isEnabled)
                .help("Искать новинки в каталогах сейчас")
            }
            if !isEmbedded {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .task { await center.reload() }
        // Список открыли — уведомлять о показанном больше не нужно, баннер гаснет.
        .onAppear { center.markShown() }
        .onDisappear { center.markShown() }
        // Книга из каталога легла на полку — убрать её из найденного.
        .onChange(of: center.importedCount) { center.refreshShelf() }
    }

    @ViewBuilder
    private var findingsSection: some View {
        if center.findings.isEmpty {
            Section {
                Text(emptyText).foregroundStyle(.secondary)
            }
        } else {
            Section("Нашлось") {
                ForEach(center.findings) { finding in
                    ReleaseFindingRow(finding: finding, center: center)
                }
            }
        }
    }

    private var emptyText: String {
        if center.targets.isEmpty {
            return String(localized: "Пока не за кем следить. Оцените книгу на 4–5 или дочитайте две книги автора — MBook начнёт искать его новые книги; начатый цикл — его продолжение. Можно и самим: «Следить за автором» в карточке книги.")
        }
        if center.lastCheck == nil {
            return String(localized: "Ещё не проверяли. Проверка идёт сама раз в неделю — или нажмите «Проверить сейчас».")
        }
        return String(localized: "Нового пока нет.")
    }
}

/// Состояние проверки: когда, чем кончилась, нет каталогов.
struct NewReleasesStatusSection: View {
    @Bindable var center: NewReleasesCenter

    var body: some View {
        if !center.isEnabled {
            Section {
                Toggle("Искать новинки", isOn: $center.isEnabled)
            } footer: {
                Text("Поиск новинок выключен — список не обновляется.")
            }
        } else if !center.hasCatalogs {
            Section {
                Label("Подключите каталог OPDS: новинки ищутся в ваших каталогах.", systemImage: "globe")
                    .foregroundStyle(.secondary)
            }
        } else if center.isChecking || center.lastCheck != nil || !center.problems.isEmpty {
            Section {
                if center.isChecking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Ищу в каталогах и на FantLab…").foregroundStyle(.secondary)
                    }
                } else if let last = center.lastCheck {
                    Text("Проверено \(last.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary)
                    if center.isPartial {
                        Text("Проверено не всё — продолжу при следующем запуске.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(center.problems, id: \.self) { problem in
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}

/// Находка: что за книга, почему, где есть, «Скачать» и «Скрыть».
struct ReleaseFindingRow: View {
    let finding: ReleaseFinding
    let center: NewReleasesCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(finding.title).font(.headline)
            if !finding.authorLine.isEmpty {
                Text(finding.authorLine).font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(finding.reasons, id: \.self) { reason in
                Label(reason.text, systemImage: Self.icon(reason))
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
            Text(finding.catalogLine).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                downloadControl
                Spacer()
                if let link = finding.link {
                    Link(destination: link) { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Книга на FantLab")
                        .help("Книга на FantLab")
                }
                Button("Скрыть") { center.hide(finding) }
                    .buttonStyle(.borderless)
                    .help("Больше не показывать эту книгу — и на других устройствах")
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            ForEach(finding.offers) { offer in
                Button("Скачать: «\(offer.catalog.title)», \(offer.format)", systemImage: "arrow.down.circle") {
                    center.download(finding, offer: offer)
                }
            }
            Button("Скрыть", systemImage: "eye.slash") { center.hide(finding) }
        }
    }

    @ViewBuilder
    private var downloadControl: some View {
        switch center.downloadState(finding) {
        case .active:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Скачиваю…").font(.callout).foregroundStyle(.secondary)
            }
        case .done:
            Label("На полке", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.green)
        case .none, .failed:
            VStack(alignment: .leading, spacing: 2) {
                if finding.offers.count > 1 {
                    Menu {
                        ForEach(finding.offers) { offer in
                            Button("«\(offer.catalog.title)», \(offer.format)") { center.download(finding, offer: offer) }
                        }
                    } label: {
                        Label("Скачать", systemImage: "arrow.down.circle")
                    } primaryAction: {
                        center.download(finding)
                    }
                    .fixedSize()
                } else {
                    Button { center.download(finding) } label: { Label("Скачать", systemImage: "arrow.down.circle") }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                if case .failed(let message) = center.downloadState(finding) {
                    Text(message).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                }
            }
        }
    }

    static func icon(_ reason: ReleaseReason) -> String {
        switch reason {
        case .nextInSeries: "books.vertical"
        case .newByAuthor: "person"
        case .wishlist: "bookmark"
        }
    }
}

/// Циклы, у которых следующей книги ещё нет в каталогах или она не издана.
struct NewReleasesWaitingSection: View {
    let center: NewReleasesCenter

    private var rows: [(name: String, wait: ReleaseCheckState.SeriesWait)] {
        center.targets.series.compactMap { series in center.waiting[series.key].map { (series.name, $0) } }
    }

    var body: some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows, id: \.name) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("«\(row.name)»: № \(row.wait.index) — «\(row.wait.title)»")
                        Text(row.wait.isPublished ? String(localized: "Пока нет в ваших каталогах") : String(localized: "Ещё не издана"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Ждём продолжения")
            } footer: {
                Text("Номер и название следующей книги — с FantLab. Появится в каталоге — будет в списке и в уведомлении.")
            }
        }
    }
}

/// Кого и что отслеживаем: авторы (с причиной), циклы, «Хочу прочитать», «Не следить».
struct NewReleasesTrackedSection: View {
    let center: NewReleasesCenter
    @State private var showsAuthors = false
    @State private var showsSeries = false

    var body: some View {
        Section {
            if center.scope.includesAuthors {
                DisclosureGroup(isExpanded: $showsAuthors) {
                    ForEach(center.targets.authors) { author in
                        NavigationLink {
                            AuthorReleasesView(center: center, name: author.name)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(author.name)
                                Text(author.whyText).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .contextMenu {
                            Button("Не следить", systemImage: "bell.slash") { center.follow(author.name, false) }
                        }
                    }
                    ForEach(center.unfollowed) { choice in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(choice.name).foregroundStyle(.secondary)
                                Text("Не следить").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Вернуть") { center.clearChoice(choice.name) }
                                .buttonStyle(.borderless)
                                .help("Пусть решает полка: оценки и дочитанные книги")
                        }
                    }
                } label: {
                    LabeledContent("Авторы", value: "\(center.targets.authors.count)")
                }
            }
            DisclosureGroup(isExpanded: $showsSeries) {
                ForEach(center.targets.series) { series in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(series.name)
                        if let next = series.next {
                            Text("Ждём № \(next)").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Без номеров — по составу цикла на FantLab").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } label: {
                LabeledContent("Циклы", value: "\(center.targets.series.count)")
            }
            LabeledContent("Из «Хочу прочитать»", value: "\(center.targets.wishes.count)")
        } header: {
            Text("Слежу")
        } footer: {
            Text("Автор — сам, если у вас есть его книга с оценкой 4–5 или две дочитанные без оценки; цикл — если начали хоть одну книгу. «Следить» и «Не следить» — в карточке книги или автора; выбор общий с другими устройствами.")
        }
    }
}

/// Карточка автора для новинок: следить или нет, почему, что нашлось и что есть на полке.
public struct AuthorReleasesView: View {
    let center: NewReleasesCenter
    let name: String

    public init(center: NewReleasesCenter, name: String) {
        self.center = center
        self.name = name
    }

    public var body: some View {
        List {
            Section {
                ReleaseFollowToggle(center: center, name: name)
                if center.choice(for: name) != nil {
                    Button("Пусть решает полка") { center.clearChoice(name) }
                }
                if let link = center.fantLabLink(for: name) {
                    Link(destination: link) { Label("Автор на FantLab", systemImage: "safari") }
                }
            } footer: {
                Text(statusText)
            }
            let found = center.findings(by: name)
            if !found.isEmpty {
                Section("Нашлось") {
                    ForEach(found) { finding in ReleaseFindingRow(finding: finding, center: center) }
                }
            }
            let books = center.books(by: name)
            if !books.isEmpty {
                Section("На полке") {
                    ForEach(books.sorted { ($0.year ?? 0, $0.title) > ($1.year ?? 0, $1.title) }) { book in
                        HStack {
                            Text(book.title)
                            Spacer()
                            if let rating = book.rating {
                                Text(String(repeating: "★", count: rating)).font(.caption).foregroundStyle(.secondary)
                            } else if book.isFinished {
                                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(name)
    }

    private var statusText: String {
        switch center.choice(for: name) {
        case true?: return String(localized: "Вы выбрали следить: раз в неделю MBook ищет новые книги автора в ваших каталогах.")
        case false?: return String(localized: "Вы выбрали не следить: новые книги автора не ищутся, даже если вы оцените его книги.")
        case nil:
            if let target = center.autoTarget(for: name) {
                return String(localized: "Слежу сам: \(target.whyText).")
            }
            return String(localized: "Не слежу: нет книги с оценкой 4–5 и двух дочитанных. Можно включить самим.")
        }
    }
}

/// «Следить за автором» — переключатель: включённый по полке выключается в «Не следить».
public struct ReleaseFollowToggle: View {
    let center: NewReleasesCenter
    let name: String

    public init(center: NewReleasesCenter, name: String) {
        self.center = center
        self.name = name
    }

    public var body: some View {
        Toggle(isOn: Binding(get: { center.isTracked(name) }, set: { center.follow(name, $0) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Следить за автором")
                Text(name).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Карточка книги (iPhone и iPad): следить ли за её авторами.
public struct ReleaseFollowSection: View {
    let record: BookRecord
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?

    public init(record: BookRecord) {
        self.record = record
    }

    private var authors: [String] {
        var seen = Set<String>()
        return record.authors.filter { !AuthorName($0).isEmpty && seen.insert(AuthorName($0).key).inserted }
    }

    public var body: some View {
        if let center = updates?.releases, center.isEnabled, center.scope.includesAuthors, ReleaseTargets.counts(record), !authors.isEmpty {
            Section {
                ForEach(authors, id: \.self) { name in
                    ReleaseFollowToggle(center: center, name: name)
                    NavigationLink {
                        AuthorReleasesView(center: center, name: name)
                    } label: {
                        Text("Автор и его новинки")
                    }
                }
            } header: {
                Text("Новинки")
            } footer: {
                Text("Раз в неделю MBook ищет новые книги автора в ваших каталогах OPDS и сообщает, если нашлось.")
            }
        }
    }
}

/// Меню обложки на Mac: следить ли за авторами книги.
public struct ReleaseFollowMenu: View {
    let record: BookRecord
    let center: NewReleasesCenter

    public init(record: BookRecord, center: NewReleasesCenter) {
        self.record = record
        self.center = center
    }

    public var body: some View {
        let authors = record.authors.filter { !AuthorName($0).isEmpty }
        if center.isEnabled, center.scope.includesAuthors, ReleaseTargets.counts(record), !authors.isEmpty {
            Menu("Новинки автора") {
                ForEach(authors, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: { center.isTracked(name) }, set: { center.follow(name, $0) }))
                }
            }
        }
    }
}

/// Раздел настроек «Новое для вас».
public struct NewReleasesSettingsSection: View {
    @Bindable var center: NewReleasesCenter

    public init(center: NewReleasesCenter) {
        self.center = center
    }

    public var body: some View {
        Section {
            Toggle("Искать новинки", isOn: $center.isEnabled)
            if center.isEnabled {
                Picker("Что искать", selection: $center.scope) {
                    ForEach(ReleaseScope.allCases) { scope in Text(scope.title).tag(scope) }
                }
                Toggle("Уведомлять о найденном", isOn: $center.notifies)
                HStack {
                    if center.isChecking {
                        ProgressView().controlSize(.small)
                        Text("Проверяю…").foregroundStyle(.secondary)
                    } else if let last = center.lastCheck {
                        Text("Проверено \(last.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Проверить сейчас") { Task { await center.check(force: true) } }
                        .disabled(center.isChecking)
                }
            }
        } header: {
            Text("Новое для вас")
        } footer: {
            Text("Раз в неделю MBook ищет в ваших каталогах OPDS продолжения начатых циклов, новые книги авторов, которых вы оценили на 4–5 (или дочитали две их книги), и книги из «Хочу прочитать». Состав циклов и библиография — с FantLab. Уведомление — одно на проверку; что уже на полке или скачивается, не показывается.")
        }
    }
}

/// Над полкой (iPhone): нашлось новое — открыть список.
public struct NewReleasesBanner: View {
    let center: NewReleasesCenter
    let open: () -> Void

    public init(center: NewReleasesCenter, open: @escaping () -> Void) {
        self.center = center
        self.open = open
    }

    public var body: some View {
        if center.isEnabled, center.newCount > 0, let first = center.findings.first {
            Button(action: open) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Новое для вас: \(center.newCount)").font(.subheadline.weight(.semibold))
                        Text(first.noticeLine).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(14)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
