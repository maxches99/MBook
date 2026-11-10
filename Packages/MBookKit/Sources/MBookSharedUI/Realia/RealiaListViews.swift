import MBookReader
import SwiftUI

// MARK: - Табель о рангах, реалии книги и настройки (ADR-120)

/// Лестница Табели о рангах: 14 ступеней, у каждой — чины по родам службы и
/// обращение; ступень открытого чина выделена, рядом — герои книги с этим чином.
struct RankLadderView: View {
    let ladder: RankLadder
    let highlight: Int?
    let persons: [RankedPerson]
    /// В карточке — только чины и обращение, без подписей родов службы.
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(ladder.rows) { row in
                RankLadderRow(row: row, isHighlighted: row.rankClass == highlight, compact: compact,
                              persons: persons.filter { $0.rankClass == row.rankClass })
                if row.rankClass < 14 { Divider() }
            }
        }
    }
}

private struct RankLadderRow: View {
    let row: RankLadder.Row
    let isHighlighted: Bool
    let compact: Bool
    let persons: [RankedPerson]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(RankLadder.roman(row.rankClass))
                .font(.subheadline.weight(.semibold).monospaced())
                .frame(width: 38, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                RankLadderLine(title: String(localized: "Гражданские"), names: row.civil, compact: compact)
                RankLadderLine(title: String(localized: "Военные"), names: row.military, compact: compact)
                RankLadderLine(title: String(localized: "Флот"), names: row.navy, compact: compact)
                RankLadderLine(title: String(localized: "Двор"), names: row.court, compact: compact)
                if let address = row.address {
                    Text(address)
                        .font(.caption)
                        .italic()
                        .foregroundStyle(.secondary)
                }
                if !persons.isEmpty {
                    Label(persons.map(\.name).joined(separator: ", "), systemImage: "person.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tint)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .background(isHighlighted ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct RankLadderLine: View {
    let title: String
    let names: [String]
    let compact: Bool

    var body: some View {
        if !names.isEmpty {
            if compact {
                Text(names.joined(separator: ", "))
                    .font(.footnote)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(names.joined(separator: ", "))
                        .font(.subheadline)
                }
            }
        }
    }
}

/// Лестница целиком: для года книги, с героями из прочитанного.
struct RankLadderScreen: View {
    let controller: RealiaController
    let highlight: Int?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let ladder = controller.ladder {
                    RankLadderView(ladder: ladder, highlight: highlight, persons: controller.persons)
                }
                if !controller.persons.isEmpty {
                    RankedPeopleList(people: controller.persons)
                }
            }
            .padding()
        }
        .task { await controller.refreshPersons() }
    }

    private var caption: String {
        if let year = controller.year, year >= 1884 {
            return String(localized: "Лестница после реформы 1884 года: армейские обер-офицеры — на класс выше, майора нет. I класс — высший.")
        }
        return String(localized: "Лестница до реформы 1884 года. I класс — высший, XIV — низший; по клеткам — чины, равные друг другу.")
    }
}

/// Кто кого старше: герои по чину, от старшего к младшему.
private struct RankedPeopleList: View {
    let people: [RankedPerson]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Кто кого старше")
                .font(.headline)
            ForEach(people) { person in
                HStack {
                    Text(person.name)
                    Spacer()
                    Text(person.rankClass.map { "\(person.rankTitle), \(RankLadder.roman($0))" } ?? person.rankTitle)
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
            }
            Text("Чины найдены рядом с именами в уже прочитанном тексте: «майор Ковалёв», «Тушин, капитан».")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Реалии книги

/// Все реалии книги по главам — до места чтения, дальше ни слова.
struct RealiaListView: View {
    let controller: RealiaController

    var body: some View {
        Group {
            if let list = controller.list {
                if list.isEmpty {
                    ContentUnavailableView("Реалий пока нет", systemImage: "text.book.closed",
                                           description: Text("В прочитанном не нашлось слов из словаря реалий."))
                } else {
                    RealiaChapterSections(controller: controller, list: list)
                }
            } else {
                ProgressView("Ищем реалии в прочитанном…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await controller.loadList() }
    }
}

private struct RealiaChapterSections: View {
    let controller: RealiaController
    let list: [RealiaController.ChapterList]

    var body: some View {
        List {
            ForEach(list) { chapter in
                Section(chapter.title.isEmpty ? String(localized: "Глава \(chapter.spine + 1)") : chapter.title) {
                    ForEach(chapter.items) { item in
                        RealiaListRow(controller: controller, item: item)
                    }
                }
            }
            Section {
                EmptyView()
            } footer: {
                Text("Только до места чтения: дальше список не заглядывает.")
            }
        }
    }
}

private struct RealiaListRow: View {
    let controller: RealiaController
    let item: RealiaController.ChapterList.Item

    var body: some View {
        NavigationLink {
            if let card = controller.card(for: item.match) {
                RealiaCardContent(controller: controller, card: card)
                    .navigationTitle(item.entry.title)
            }
        } label: {
            HStack {
                Label(item.entry.title, systemImage: item.entry.section.symbol)
                Spacer()
                if item.count > 1 {
                    Text(verbatim: "×\(item.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Настройки

/// «Реалии и чины» в меню книги: включение, плотность, скрытые слова, листы.
struct RealiaSettingsView: View {
    let controller: RealiaController

    var body: some View {
        Form {
            Section {
                Toggle("Отмечать реалии в тексте", isOn: Binding(
                    get: { controller.settings.enabled == true },
                    set: { controller.setEnabled($0) }
                ))
                if controller.settings.enabled == true {
                    RealiaDensityPicker(controller: controller)
                }
            } footer: {
                Text("Старые слова — чины, деньги, меры, одежда, утварь — отмечаются точками под словом, в главе только первый раз. Тап — пояснение и пересчёт.")
            }
            Section {
                NavigationLink {
                    RealiaListView(controller: controller).navigationTitle("Реалии книги")
                } label: {
                    Label("Реалии книги", systemImage: "list.bullet.rectangle")
                }
                NavigationLink {
                    RankLadderScreen(controller: controller, highlight: nil).navigationTitle("Табель о рангах")
                } label: {
                    Label("Табель о рангах", systemImage: "chevron.up.2")
                }
            }
            RealiaHiddenSection(controller: controller)
            Section {
                EmptyView()
            } footer: {
                RealiaAboutFooter(count: controller.dictionary?.entries.count)
            }
        }
    }
}

private struct RealiaDensityPicker: View {
    let controller: RealiaController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Плотность")
                Spacer()
                Text(label).foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(controller.settings.density) }, set: { controller.setDensity(Int($0.rounded())) }),
                   in: 1...3, step: 1)
        }
    }

    private var label: String {
        switch controller.settings.density {
        case 1: String(localized: "только редкие слова")
        case 2: String(localized: "редкие и полузнакомые")
        default: String(localized: "все, и знакомые")
        }
    }
}

private struct RealiaHiddenSection: View {
    let controller: RealiaController

    var body: some View {
        let hidden = controller.hiddenTitles
        if !hidden.isEmpty {
            Section {
                Text(hidden.joined(separator: ", "))
                    .font(.subheadline)
                Button("Показать все снова") { controller.unhideAll() }
            } header: {
                Text("Скрытые слова")
            }
        }
    }
}

private struct RealiaAboutFooter: View {
    let count: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let count {
                Text("Статей в словаре MBook: \(count). Пояснения свои, меры — в точных метрических значениях.")
            }
            Text("Деньги «на наши» — оценка по цене ржаной муки и хлеба тогда и осенью 2026 года, а не курс. Курс ассигнаций — по году, когда книга написана.")
            Text("Слова, которых нет в словаре, можно выделить и выбрать «Объяснить реалию» — ответит модель на устройстве, с пометкой «объяснение модели».")
        }
    }
}
