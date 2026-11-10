import MBookReader
import SwiftUI

// MARK: - Карточка реалии (ADR-120)

/// Карточка: пояснение словаря, пересчёт под год книги, место чина на лестнице и
/// «Скрыть это слово». Тело разбито на мелкие части — компилятор проверяет их быстро.
struct RealiaCardContent: View {
    let controller: RealiaController
    let card: RealiaCard
    /// nil — кнопки «Скрыть» нет (карточка внутри листа).
    var onHide: (() -> Void)?

    var body: some View {
        List {
            RealiaCardHeader(card: card)
            RealiaFactsSection(card: card)
            if card.entry.rank != nil, card.entry.rank?.track != .address {
                RealiaRankSection(controller: controller, card: card)
            }
            if let onHide {
                Section {
                    Button("Скрыть это слово", systemImage: "eye.slash", role: .destructive, action: onHide)
                } footer: {
                    Text("Слово больше не будет отмечено ни в одной книге. Вернуть — в «Реалии и чины».")
                }
            }
        }
        .task(id: card.entry.id) {
            if card.entry.rank != nil { await controller.refreshPersons() }
        }
    }
}

private struct RealiaCardHeader: View {
    let card: RealiaCard

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(card.entry.section.title, systemImage: card.entry.section.symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(card.entry.title)
                    .font(.title3.weight(.semibold))
                if let surface = card.match?.surface,
                   RealiaDictionary.normalize(surface) != RealiaDictionary.normalize(card.entry.title) {
                    Text("В тексте: «\(surface)»")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(card.entry.explanation)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                if let era = card.entry.era {
                    Text("В ходу: \(era)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } footer: {
            Text("Пояснение — из словаря реалий MBook.")
        }
    }
}

/// «Сколько это»: меры — в метрических единицах, деньги — в серебре и примерно на наши.
private struct RealiaFactsSection: View {
    let card: RealiaCard

    private var facts: RealiaFacts { card.facts }

    var body: some View {
        if facts.exact != nil || facts.nominal != nil || facts.silver != nil || facts.today != nil {
            Section {
                if let exact = facts.exact { RealiaFactRow(label: String(localized: "Мера"), value: exact) }
                if let quantity = facts.quantity { RealiaFactRow(label: String(localized: "В тексте"), value: quantity) }
                if let nominal = facts.nominal { RealiaFactRow(label: String(localized: "Номинал"), value: nominal) }
                if let rate = facts.rate {
                    RealiaFactRow(label: String(localized: "Ассигнаций за рубль серебром"), value: rate)
                }
                if let silver = facts.silver { RealiaFactRow(label: String(localized: "Серебром"), value: silver) }
                if let today = facts.today {
                    RealiaFactRow(label: facts.perRuble ? String(localized: "Рубль на наши деньги") : String(localized: "На наши деньги"),
                                  value: today.text)
                }
            } header: {
                Text("Сколько это")
            } footer: {
                if facts.today != nil || facts.rate != nil { RealiaMoneyFootnote(card: card) }
            }
        }
    }
}

private struct RealiaFactRow: View {
    let label: String
    let value: String

    var body: some View {
        LabeledContent(label) {
            Text(value)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }
}

/// Откуда оценка: она по хлебу, а не по курсу, и зависит от года книги.
private struct RealiaMoneyFootnote: View {
    let card: RealiaCard

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let today = card.facts.today {
                Text("Оценка, а не курс: сколько ржаной муки и хлеба можно было купить на эти деньги тогда и сколько они стоят осенью 2026 года.")
                if today.isAssumedPeriod {
                    Text("Год книги неизвестен — считаем по ценам первой половины XIX века.")
                } else if let year = card.year {
                    Text("Цены — времени, когда книга написана (\(String(year))), а не времени героев.")
                }
            }
            if card.facts.rate != nil {
                Text("Курс ассигнаций — примерный, по году книги; в 1839 году его закрепили: 3 руб. 50 коп. ассигнациями за рубль серебром.")
            }
        }
    }
}

/// Чин: класс, обращение, место на лестнице и кто из героев старше.
private struct RealiaRankSection: View {
    let controller: RealiaController
    let card: RealiaCard

    var body: some View {
        Section {
            if let value = card.facts.rankClass {
                RealiaFactRow(label: String(localized: "Класс Табели о рангах"), value: RankLadder.roman(value))
                if let after = card.facts.rankClassAfter1884 {
                    RealiaFactRow(label: String(localized: "С 1884 года"), value: RankLadder.roman(after))
                }
                if let address = card.facts.address {
                    RealiaFactRow(label: String(localized: "Обращение"), value: address)
                }
                RealiaSeniority(controller: controller, rankClass: value)
            } else {
                Text("Вне Табели о рангах: нижний чин или должность, а не классный чин.")
                    .foregroundStyle(.secondary)
            }
            if let ladder = controller.ladder {
                NavigationLink {
                    RankLadderScreen(controller: controller, highlight: card.facts.rankClass)
                        .navigationTitle("Табель о рангах")
                } label: {
                    Label("Табель о рангах", systemImage: "chevron.up.2")
                }
                RankLadderView(ladder: ladder, highlight: card.facts.rankClass, persons: controller.persons, compact: true)
            }
        } header: {
            Text("Чин")
        }
    }
}

/// Кто из героев старше и младше этого чина — по прочитанному.
private struct RealiaSeniority: View {
    let controller: RealiaController
    let rankClass: Int

    var body: some View {
        let order = RankAttribution.compare(controller.persons, toClass: rankClass)
        if !controller.personsLoaded {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Ищем чины героев в прочитанном…").foregroundStyle(.secondary)
            }
        } else if order.senior.isEmpty, order.equal.isEmpty, order.junior.isEmpty {
            Text("В прочитанном чины героев не названы.")
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if !order.senior.isEmpty { RealiaPeopleLine(title: String(localized: "Старше"), people: order.senior) }
                if !order.equal.isEmpty { RealiaPeopleLine(title: String(localized: "Вровень"), people: order.equal) }
                if !order.junior.isEmpty { RealiaPeopleLine(title: String(localized: "Младше"), people: order.junior) }
                Text("Только по уже прочитанному.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct RealiaPeopleLine: View {
    let title: String
    let people: [RankedPerson]

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(people.map { "\($0.name) — \($0.rankTitle)" }.joined(separator: ", "))
                .font(.subheadline)
        }
    }
}

// MARK: - Объяснение модели

/// Ответ модели на устройстве для слова, которого нет в словаре: подписан как
/// объяснение модели и справкой себя не выдаёт.
struct RealiaExplanationView: View {
    let controller: RealiaController

    var body: some View {
        List {
            if let explanation = controller.explanation {
                Section {
                    RealiaExplanationBody(explanation: explanation)
                } header: {
                    Label("Объяснение модели", systemImage: "sparkles")
                } footer: {
                    Text("Это не справка: слова нет в словаре, и модель на устройстве могла ошибиться.")
                }
            }
        }
    }
}

private struct RealiaExplanationBody: View {
    let explanation: RealiaExplanation

    var body: some View {
        switch explanation.state {
        case .unavailable(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text("Слова «\(explanation.word)» нет в словаре реалий, а модель на устройстве недоступна.")
                Text(message).foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(message).foregroundStyle(.secondary)
        case .working where explanation.text.isEmpty:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Модель думает…").foregroundStyle(.secondary)
            }
        case .working, .done:
            Text(explanation.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
