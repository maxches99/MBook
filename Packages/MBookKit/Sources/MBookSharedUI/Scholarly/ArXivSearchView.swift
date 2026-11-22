import Foundation
import MBookDomain
import MBookLibrary
import MBookUpdates
import Observation
import SwiftUI

/// Поиск статей на arXiv (ADR-123): слова, рубрика, автор; работа — на полку научным импортом
/// (HTML-версия книгой или PDF) или в «Хочу прочитать». Запрос можно сделать подпиской: новые
/// статьи по нему приходят сами, как статьи лент (ADR-067).
@MainActor
@Observable
final class ArXivSearchModel {
    enum ItemState: Equatable {
        case working
        case added
        case onShelf
        case wished
        case failed(String)
    }

    var query: ArXivQuery
    private(set) var results: [ScholarlyWork] = []
    private(set) var total: Int?
    private(set) var isSearching = false
    private(set) var error: String?
    private(set) var states: [String: ItemState] = [:]
    /// Запрос, по которому показана выдача, — от него «Ещё» и подписка.
    private(set) var shown: ArXivQuery?
    let store: LibraryStore
    private let client: ScholarlyClient
    private var shelf: Set<String> = []
    private var task: Task<Void, Never>?

    static let pageSize = 25

    init(store: LibraryStore, text: String = "", client: ScholarlyClient = ScholarlyClient()) {
        self.store = store
        self.client = client
        query = ArXivQuery(text: text)
    }

    var canSearch: Bool { query.expression != nil && !isSearching }
    var canLoadMore: Bool { !isSearching && total.map { results.count < $0 } ?? false && !results.isEmpty }

    func search() {
        guard query.expression != nil else { return }
        task?.cancel()
        results = []
        total = nil
        error = nil
        shown = query
        load(query, start: 0)
    }

    func loadMore() {
        guard let shown, canLoadMore else { return }
        load(shown, start: results.count)
    }

    private func load(_ query: ArXivQuery, start: Int) {
        isSearching = true
        task = Task {
            if shelf.isEmpty { await refreshShelf() }
            do {
                let page = try await client.search(query, start: start, count: Self.pageSize)
                guard !Task.isCancelled else { return }
                let known = Set(results.compactMap(Self.key))
                results += page.works.filter { Self.key($0).map { !known.contains($0) } ?? true }
                total = page.total
                for work in page.works {
                    if let key = Self.key(work), shelf.contains(key), states[key] == nil { states[key] = .onShelf }
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
            isSearching = false
        }
    }

    private func refreshShelf() async {
        shelf = Set(await store.books().compactMap { $0.scholarly?.arxiv.flatMap(ArXivID.parse)?.id })
    }

    static func key(_ work: ScholarlyWork) -> String? { work.metadata.arxiv.flatMap(ArXivID.parse)?.id }

    func state(_ work: ScholarlyWork) -> ItemState? { Self.key(work).flatMap { states[$0] } }

    func add(_ work: ScholarlyWork) {
        guard let key = Self.key(work) else { return }
        states[key] = .working
        Task {
            do {
                switch try await ScholarlyImporter(store: store, client: client).importWork(.arxiv(ArXivID(id: key))) {
                case .added: states[key] = .added
                case .duplicate: states[key] = .onShelf
                case .wishlisted: states[key] = .wished
                }
                shelf.insert(key)
            } catch {
                states[key] = .failed(error.localizedDescription)
            }
        }
    }

    func wish(_ work: ScholarlyWork) {
        guard let key = Self.key(work), let id = ArXivID.parse(key) else { return }
        Task {
            let item = ScholarlyImporter.wishlistItem(for: .arxiv(id), work: work, landing: id.absURL)
            if (try? await store.saveWishlistItem(item)) != nil { states[key] = .wished }
        }
    }
}

/// Рубрики, которые ищут чаще всего; остальные — словами в запросе (`cat:…` не нужен).
@MainActor
enum ArXivCategories {
    static let common: [(code: String, title: LocalizedStringKey)] = [
        ("cs.AI", "Искусственный интеллект"),
        ("cs.CL", "Обработка языка"),
        ("cs.CV", "Компьютерное зрение"),
        ("cs.LG", "Машинное обучение"),
        ("stat.ML", "Статистическое обучение"),
        ("cs.CR", "Криптография и безопасность"),
        ("cs.DS", "Алгоритмы и структуры данных"),
        ("cs.PL", "Языки программирования"),
        ("cs.RO", "Робототехника"),
        ("cs.SE", "Программная инженерия"),
        ("math", "Математика — вся"),
        ("math.AG", "Алгебраическая геометрия"),
        ("math.CO", "Комбинаторика"),
        ("math.NT", "Теория чисел"),
        ("math.PR", "Теория вероятностей"),
        ("quant-ph", "Квантовая физика"),
        ("hep-th", "Физика высоких энергий: теория"),
        ("gr-qc", "Общая теория относительности"),
        ("cond-mat", "Конденсированные среды — все"),
        ("astro-ph", "Астрофизика — вся"),
        ("q-bio", "Количественная биология — вся"),
        ("econ", "Экономика — вся"),
    ]
}

public struct ArXivSearchView: View {
    @State private var model: ArXivSearchModel
    @State private var expanded: Set<String> = []
    @State private var asksSubscription = false
    @State private var subscription: String?
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    public init(store: LibraryStore, text: String = "") {
        _model = State(wrappedValue: ArXivSearchModel(store: store, text: text))
    }

    public var body: some View {
        NavigationStack {
            Form {
                querySection
                if let error = model.error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if model.shown != nil { resultsSection }
                if let shown = model.shown, updates != nil, !model.results.isEmpty {
                    subscriptionSection(shown)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Статьи на arXiv")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Искать") { model.search() }.disabled(!model.canSearch)
                }
            }
            .task { if model.query.expression != nil, model.shown == nil { model.search() } }
            .confirmationDialog("Подписка на запрос", isPresented: $asksSubscription, titleVisibility: .visible) {
                Button("Каждая статья — на полку") { subscribe(.perArticle) }
                Button("Аннотации — выпуском раз в неделю") { subscribe(.digest) }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Новые статьи по этому запросу будут приходить сами, как статьи из лент. Подписку можно поменять или убрать в «Лентах».")
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }

    private var querySection: some View {
        Section {
            TextField(text: $model.query.text, prompt: Text(verbatim: "mixture of experts")) { Text("Слова") }
                .autocorrectionDisabled()
                .onSubmit { model.search() }
            Picker("Рубрика", selection: category) {
                Text("Все рубрики").tag("")
                ForEach(ArXivCategories.common, id: \.code) { item in
                    Text(item.title) + Text(verbatim: " · \(item.code)")
                }
            }
            TextField(text: author, prompt: Text(verbatim: "Tegmark")) { Text("Автор") }
                .autocorrectionDisabled()
                .onSubmit { model.search() }
            Picker("Порядок", selection: $model.query.sort) {
                Text("По соответствию").tag(ArXivQuery.Sort.relevance)
                Text("Сначала новые").tag(ArXivQuery.Sort.submittedDate)
            }
        } footer: {
            Text("«Фраза в кавычках» ищется целиком. Статья ложится на полку книгой из HTML-версии с формулами, а если её нет — PDF; вид выбирается в настройках, в разделе «Научный режим».")
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        Section {
            if model.results.isEmpty, !model.isSearching, model.error == nil {
                Text("Ничего не нашлось").foregroundStyle(.secondary)
            }
            ForEach(model.results, id: \.metadata.arxiv) { work in
                row(work)
            }
            if model.isSearching {
                HStack { ProgressView(); Text("Ищу на arXiv…").foregroundStyle(.secondary) }
            } else if model.canLoadMore {
                Button("Ещё") { model.loadMore() }
            }
        } header: {
            if let total = model.total { Text("Найдено: \(total)") }
        }
    }

    private func row(_ work: ScholarlyWork) -> some View {
        let key = ArXivSearchModel.key(work) ?? work.title
        return VStack(alignment: .leading, spacing: 6) {
            Text(work.title).font(.headline)
            if !work.authors.isEmpty {
                Text(Self.authors(work.authorLine)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Text(Self.details(work)).font(.caption).foregroundStyle(.secondary)
            if let abstract = work.abstract {
                Text(abstract)
                    .font(.callout)
                    .lineLimit(expanded.contains(key) ? nil : 3)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
                    }
            }
            HStack(spacing: 16) {
                addButton(work)
                if model.state(work) == nil || model.state(work) == .wished {
                    Button {
                        model.wish(work)
                    } label: {
                        Label(model.state(work) == .wished ? "В «Хочу прочитать»" : "Хочу прочитать",
                              systemImage: model.state(work) == .wished ? "bookmark.fill" : "bookmark")
                    }
                    .disabled(model.state(work) == .wished)
                }
                Spacer()
                if let url = work.metadata.url {
                    Button { openURL(url) } label: { Image(systemName: "safari") }
                        .accessibilityLabel(Text("Страница на arXiv"))
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
            if case .failed(let message) = model.state(work) {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func addButton(_ work: ScholarlyWork) -> some View {
        switch model.state(work) {
        case .working:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Скачиваю…").foregroundStyle(.secondary) }
        case .added, .onShelf:
            Label("На полке", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .wished, .failed, nil:
            Button { model.add(work) } label: { Label("На полку", systemImage: "plus.circle") }
        }
    }

    private func subscriptionSection(_ shown: ArXivQuery) -> some View {
        Section {
            if updates?.articleFeeds.isSubscribed(arXiv: shown) == true || subscription != nil {
                Label(subscription ?? String(localized: "Подписка на этот запрос уже есть"), systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                Button("Подписаться на этот запрос…", systemImage: "dot.radiowaves.up.forward") { asksSubscription = true }
            }
        } footer: {
            Text("arXiv выпускает новые статьи раз в сутки по будням — подписка проверяется дважды в день.")
        }
    }

    private func subscribe(_ mode: ArticleFeed.Mode) {
        guard let shown = model.shown, let feeds = updates?.articleFeeds else { return }
        Task {
            do {
                try await feeds.subscribe(arXiv: shown, mode: mode)
                subscription = String(localized: "Подписка оформлена: «\(shown.title)»")
            } catch {
                subscription = error.localizedDescription
            }
        }
    }

    private var category: Binding<String> {
        Binding { model.query.category ?? "" } set: { model.query.category = $0.isEmpty ? nil : $0 }
    }

    private var author: Binding<String> {
        Binding { model.query.author ?? "" } set: { model.query.author = $0.isEmpty ? nil : $0 }
    }

    static func authors(_ names: [String]) -> String {
        guard names.count > 4 else { return names.joined(separator: ", ") }
        return names.prefix(3).joined(separator: ", ") + String(localized: " и ещё \(names.count - 3)")
    }

    static func details(_ work: ScholarlyWork) -> String {
        var parts: [String] = []
        if let year = work.year { parts.append(String(year)) }
        if let primary = work.subjects.first { parts.append(primary) }
        if let id = work.metadata.arxiv { parts.append("arXiv:\(id)") }
        if let journal = work.metadata.container { parts.append(journal) }
        return parts.joined(separator: " · ")
    }
}
