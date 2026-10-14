import Foundation
import MBookLibrary
import MBookReader
import SwiftUI
import UniformTypeIdentifiers

// Маршруты чтения (ADR-108): выбор порядка в оглавлении, лист маршрутов, редактор
// своего маршрута. Общее для iOS и Mac.

extension UTType {
    /// Файл своего маршрута `.mbookroute` — JSON.
    static var mbookRoute: UTType { UTType(filenameExtension: RouteFile.fileExtension, conformingTo: .json) ?? .json }
}

// MARK: - Оглавление с маршрутом

/// Оглавление: сверху — какой порядок выбран и кнопка «Маршруты…»; при выбранном
/// маршруте вместо глав книги — элементы маршрута.
public struct RouteAwareContents<BookContents: View>: View {
    let routes: RouteController
    let onGo: () -> Void
    let bookContents: BookContents
    @State private var showsRoutes = false

    public init(routes: RouteController, onGo: @escaping () -> Void, @ViewBuilder bookContents: () -> BookContents) {
        self.routes = routes
        self.onGo = onGo
        self.bookContents = bookContents()
    }

    public var body: some View {
        VStack(spacing: 0) {
            RouteBar(routes: routes) { showsRoutes = true }
            if let route = routes.active {
                RouteItemsList(routes: routes, route: route, onGo: onGo)
            } else {
                bookContents
            }
        }
        .sheet(isPresented: $showsRoutes) {
            RoutesSheet(routes: routes, onActivated: onGo)
            #if os(macOS)
                .frame(minWidth: 460, minHeight: 520)
            #endif
        }
    }
}

/// Строка «Порядок: книга · Маршруты…».
struct RouteBar: View {
    let routes: RouteController
    let onRoutes: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: routes.active == nil ? "book" : "point.topleft.down.to.point.bottomright.curvepath")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(routes.active?.title ?? String(localized: "Порядок книги"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let progress = routes.progress {
                    Text("\(progress.item) из \(progress.count) · \(Int(progress.fraction * 100)) %")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if routes.active != nil {
                Button("К книге") { Task { await routes.deactivate() } }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
            }
            Button("Маршруты…", action: onRoutes)
                .buttonStyle(.borderless)
                .font(.subheadline)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// Элементы выбранного маршрута — как оглавление.
struct RouteItemsList: View {
    let routes: RouteController
    let route: ReadingRoute
    let onGo: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            List {
                if route.isEstimate {
                    Label("Порядок — оценка модели на устройстве, она может ошибаться.", systemImage: "wand.and.stars")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if routes.isOffRoute {
                    Button {
                        onGo()
                        Task { await routes.returnToRoute() }
                    } label: {
                        Label("Вы вне маршрута — вернуться к нему", systemImage: "arrow.uturn.backward")
                    }
                }
                ForEach(Array(route.items.enumerated()), id: \.offset) { index, item in
                    Button {
                        onGo()
                        Task { await routes.go(toItem: index) }
                    } label: {
                        HStack {
                            Text("\(index + 1).")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 28, alignment: .trailing)
                            Text(item.title.isEmpty ? String(localized: "Без названия") : item.title)
                                .foregroundStyle(isCurrent(index) ? Color.accentColor : .primary)
                            Spacer()
                            if isCurrent(index) { Image(systemName: "book").foregroundStyle(Color.accentColor) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(index)
                }
            }
            .onAppear {
                if let item = routes.cursor?.item { proxy.scrollTo(item, anchor: .center) }
            }
        }
    }

    private func isCurrent(_ index: Int) -> Bool { routes.cursor?.item == index && !routes.isOffRoute }
}

// MARK: - Лист маршрутов

/// Все маршруты книги: порядок книги, авторские, по героям, хронология, свои.
public struct RoutesSheet: View {
    let routes: RouteController
    var onActivated: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var editing: EditorSeed?
    @State private var importing = false
    @State private var message: String?

    struct EditorSeed: Identifiable {
        let id = UUID()
        let route: ReadingRoute?
    }

    public init(routes: RouteController, onActivated: @escaping () -> Void = {}) {
        self.routes = routes
        self.onActivated = onActivated
    }

    public var body: some View {
        NavigationStack {
            List {
                if let notice = routes.notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button { choose(nil) } label: {
                        row(title: String(localized: "Порядок книги"), detail: String(localized: "Как сложил автор и издатель"),
                            count: nil, isActive: routes.active == nil, isEstimate: false, progress: nil)
                    }
                    .buttonStyle(.plain)
                }
                if routes.isPreparing {
                    Section { HStack { ProgressView(); Text("Читаю оглавление и главы…").foregroundStyle(.secondary) } }
                }
                if !routes.authorRoutes.isEmpty {
                    Section("Авторские") { ForEach(routes.authorRoutes) { routeButton($0) } }
                }
                characters
                chronology
                custom
            }
            .navigationTitle("Маршруты")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .task { await routes.prepare() }
            .sheet(item: $editing) { seed in
                RouteEditor(routes: routes, original: seed.route)
                #if os(macOS)
                    .frame(minWidth: 520, minHeight: 560)
                #endif
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.mbookRoute, .json]) { result in
                guard case .success(let url) = result else { return }
                Task { message = await routes.importFile(url) }
            }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            }
        }
    }

    // MARK: Разделы

    @ViewBuilder
    private var characters: some View {
        let list = routes.characterRoutes
        if !list.isEmpty || (routes.isModelVisible && !routes.units.isEmpty && routes.headingRoutes.isEmpty) {
            Section {
                ForEach(list) { routeButton($0) }
                if routes.headingRoutes.isEmpty, routes.isModelVisible {
                    job(routes.characterJob, idle: list.isEmpty ? String(localized: "Найти главы героев") : String(localized: "Найти заново")) {
                        routes.findCharacters()
                    }
                    if routes.hiddenCharacters > 0 || routes.showsAllCharacters {
                        Toggle(isOn: Binding(get: { routes.showsAllCharacters }, set: { routes.showsAllCharacters = $0 })) {
                            VStack(alignment: .leading) {
                                Text("Показать всех героев")
                                Text("Включая тех, кого вы ещё не встретили, — это спойлер.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("По героям")
            } footer: {
                if routes.headingRoutes.isEmpty {
                    Text("Чья это глава, определяет модель на устройстве по началу каждой главы. Без сети; ответы сохраняются.")
                } else {
                    Text("Главы названы именами героев — маршрут по заголовкам.")
                }
            }
        }
    }

    @ViewBuilder
    private var chronology: some View {
        if routes.chronologyRoute != nil || (routes.isModelVisible && routes.units.count >= 3) {
            Section {
                if let route = routes.chronologyRoute { routeButton(route) }
                if routes.isModelVisible {
                    job(routes.chronologyJob, idle: routes.chronologyRoute == nil
                        ? String(localized: "Оценить время действия глав") : String(localized: "Оценить заново")) {
                        routes.estimateChronology()
                    }
                }
            } header: {
                Text("По времени действия")
            } footer: {
                Text("Для романов с флешбэками: модель оценивает, когда происходит каждая глава. Это оценка, а не факт.")
            }
        }
    }

    private var custom: some View {
        Section("Свои") {
            ForEach(routes.custom) { route in
                routeButton(route)
                    .contextMenu { customActions(route) }
                    .swipeActions {
                        Button(role: .destructive) { Task { await routes.delete(custom: route.id) } } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                        Button { editing = EditorSeed(route: route) } label: { Label("Изменить", systemImage: "pencil") }
                            .tint(.indigo)
                    }
            }
            Button { editing = EditorSeed(route: nil) } label: { Label("Собрать маршрут…", systemImage: "plus") }
                .disabled(routes.units.isEmpty)
            Button { importing = true } label: { Label("Открыть файл маршрута…", systemImage: "square.and.arrow.down") }
        }
    }

    @ViewBuilder
    private func customActions(_ route: ReadingRoute) -> some View {
        Button { editing = EditorSeed(route: route) } label: { Label("Изменить", systemImage: "pencil") }
        if let url = try? routes.exportFile(route) {
            ShareLink(item: url) { Label("Поделиться файлом…", systemImage: "square.and.arrow.up") }
        }
        Button(role: .destructive) { Task { await routes.delete(custom: route.id) } } label: {
            Label("Удалить", systemImage: "trash")
        }
    }

    // MARK: Строки

    private func routeButton(_ route: ReadingRoute) -> some View {
        Button { choose(route) } label: {
            row(title: route.title, detail: route.detail, count: route.items.count, isActive: routes.active?.id == route.id,
                isEstimate: route.isEstimate, progress: routes.savedProgress(of: route))
        }
        .buttonStyle(.plain)
    }

    private func row(title: String, detail: String?, count: Int?, isActive: Bool, isEstimate: Bool, progress: RouteProgress?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body.weight(isActive ? .semibold : .regular))
                    if isEstimate {
                        Text("оценка")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                }
                let parts = [detail, count.map { String(localized: "\($0) гл.") },
                             progress.map { String(localized: "читали: \($0.item) из \($0.count)") }].compactMap { $0 }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isActive { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func job(_ job: RouteController.Job, idle: String, start: @escaping () -> Void) -> some View {
        switch job {
        case .working(let done, let total):
            HStack {
                ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                Text("\(done) из \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button("Стоп") { routes.cancelJob() }.buttonStyle(.borderless)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message).font(.footnote).foregroundStyle(.secondary)
                if routes.availability.isAvailable { Button(idle, action: start) }
            }
        case .idle, .done:
            if routes.availability.isAvailable {
                Button(idle, action: start).disabled(routes.isPreparing || routes.isWorking)
            } else {
                Text(routes.availability.message).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func choose(_ route: ReadingRoute?) {
        Task {
            if let route { await routes.activate(route) } else { await routes.deactivate() }
            dismiss()
            onActivated()
        }
    }
}

// MARK: - Редактор своего маршрута

/// Свой маршрут: название, выбранные главы в нужном порядке (перетаскиванием) и
/// все главы книги, чтобы добавить.
struct RouteEditor: View {
    let routes: RouteController
    let original: ReadingRoute?
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var items: [Entry]

    struct Entry: Identifiable, Hashable {
        let id = UUID()
        let item: RouteItem
    }

    init(routes: RouteController, original: ReadingRoute?) {
        self.routes = routes
        self.original = original
        _title = State(initialValue: original?.title ?? "")
        _items = State(initialValue: (original?.items ?? []).map { Entry(item: $0) })
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Название маршрута", text: $title)
                }
                Section {
                    if items.isEmpty {
                        Text("Добавьте главы из списка ниже.").foregroundStyle(.secondary)
                    }
                    ForEach(items) { entry in
                        HStack {
                            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                            Text(entry.item.title.isEmpty ? String(localized: "Без названия") : entry.item.title)
                            Spacer()
                            Button { items.removeAll { $0.id == entry.id } } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Убрать из маршрута")
                        }
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                } header: {
                    Text("Маршрут · \(items.count)")
                } footer: {
                    Text("Порядок меняется перетаскиванием.")
                }
                Section("Главы книги") {
                    ForEach(routes.units) { unit in
                        Button {
                            items.append(Entry(item: unit.item))
                        } label: {
                            HStack {
                                Text(unit.title.isEmpty ? String(localized: "Без названия") : unit.title)
                                    .padding(.leading, CGFloat(min(unit.level, 4)) * 12)
                                Spacer()
                                if items.contains(where: { $0.item.id == unit.id }) {
                                    Image(systemName: "checkmark").foregroundStyle(.secondary)
                                }
                                Image(systemName: "plus.circle").foregroundStyle(Color.accentColor)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle(original == nil ? String(localized: "Новый маршрут") : String(localized: "Маршрут"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        let route = CustomRoutes.make(title: title, items: items.map(\.item), spineCharacters: routes.lengths,
                                                      id: original?.id ?? UUID().uuidString)
                        Task {
                            await routes.save(custom: route)
                            dismiss()
                        }
                    }
                    .disabled(items.isEmpty)
                }
            }
        }
    }
}
