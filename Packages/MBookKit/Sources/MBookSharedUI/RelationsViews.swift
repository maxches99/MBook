import MBookReader
import MBookTypeset
import SwiftUI

extension RelationKind {
    /// Название вида связи для легенды и подписи.
    var title: String {
        switch self {
        case .family: String(localized: "Семья")
        case .romantic: String(localized: "Любовь")
        case .friend: String(localized: "Друзья")
        case .ally: String(localized: "Союзники")
        case .enemy: String(localized: "Враги")
        case .worksFor: String(localized: "Служба")
        case .other: String(localized: "Другое")
        }
    }

    var color: Color {
        switch self {
        case .family: .orange
        case .romantic: .pink
        case .friend: .green
        case .ally: .blue
        case .enemy: .red
        case .worksFor: .purple
        case .other: .gray
        }
    }
}

/// «Связи и события»: граф «кто кому кем приходится» и лента ключевых событий
/// по главам. Модель на устройстве; только до текущей страницы.
public struct RelationsSheet: View {
    let controller: RelationsController
    let model: ReaderViewModel
    let onClose: () -> Void
    /// Показать все упоминания имени — поиск по книге.
    let onFind: ((String) -> Void)?

    private enum Tab: String, CaseIterable, Identifiable {
        case graph, events
        var id: String { rawValue }
        var title: String {
            switch self {
            case .graph: String(localized: "Граф")
            case .events: String(localized: "События")
            }
        }
    }

    @State private var tab = Tab.graph

    public init(controller: RelationsController, model: ReaderViewModel, onClose: @escaping () -> Void, onFind: ((String) -> Void)? = nil) {
        self.controller = controller
        self.model = model
        self.onClose = onClose
        self.onFind = onFind
    }

    public var body: some View {
        NavigationStack {
            Group {
                if controller.availability.isAvailable {
                    content
                } else {
                    ContentUnavailableView {
                        Label("Недоступно", systemImage: "sparkles")
                    } description: {
                        Text(controller.availability.message)
                    } actions: {
                        Button("Проверить снова") { Task { await controller.refresh() } }
                    }
                }
            }
            .navigationTitle("Связи и события")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово", action: onClose) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 640, minHeight: 520, idealHeight: 680)
        #endif
        .task {
            await controller.refresh()
            await controller.loadSaved()
            // Читатель мог уйти назад по книге, пока экран был закрыт.
            controller.updateVisibility()
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            Picker("Раздел", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            status
            switch tab {
            case .graph: RelationsGraphView(controller: controller, model: model, onClose: onClose, onFind: onFind)
            case .events: RelationsTimeline(snapshot: controller.snapshot, chapterTitle: { model.title(forSpineIndex: $0) })
            }
            Text("Только по прочитанному — до этой страницы. Считает модель Apple Intelligence на устройстве; она может ошибаться.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var status: some View {
        switch controller.phase {
        case .working:
            VStack(alignment: .leading, spacing: 4) {
                if let fraction = controller.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
                Text("Читаю книгу и ищу связи…").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        case .failed(let message):
            HStack {
                Text(message).font(.caption).foregroundStyle(.red)
                Spacer()
                Button("Ещё раз") { controller.start() }.buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        case .idle, .done:
            if controller.isLoaded {
                HStack {
                    Text(controller.snapshot.isEmpty ? String(localized: "Пока ничего не найдено.") : String(localized: "Разобрано до вашей страницы."))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(controller.snapshot.isEmpty ? String(localized: "Разобрать прочитанное") : String(localized: "Обновить")) {
                        controller.start()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
    }
}

// MARK: - Граф

struct RelationsGraphView: View {
    let controller: RelationsController
    let model: ReaderViewModel
    let onClose: () -> Void
    let onFind: ((String) -> Void)?

    @State private var positions: [String: CGPoint] = [:]
    @State private var selected: RelationsSnapshot.Node?

    private var snapshot: RelationsSnapshot { controller.snapshot }

    var body: some View {
        Group {
            if snapshot.nodes.isEmpty {
                ContentUnavailableView(
                    "Связей пока нет", systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("Граф пополняется по ходу чтения: персонажи и связи между ними появляются, когда вы их встретили.")
                )
            } else {
                VStack(spacing: 8) {
                    graph
                    legend
                }
            }
        }
        .task(id: snapshot.edges.map(\.id) + snapshot.nodes.map(\.id)) { layout() }
        .popover(item: $selected) { node in
            NodeCard(node: node, snapshot: snapshot, model: model, onClose: {
                selected = nil
                onClose()
            }, onFind: onFind)
            #if os(iOS)
            .presentationCompactAdaptation(.sheet)
            #endif
        }
    }

    private func layout() {
        positions = RelationsLayout.positions(
            nodes: snapshot.nodes.map(\.id),
            edges: snapshot.edges.map { (from: $0.from, to: $0.to, weight: $0.weight) })
    }

    private func point(_ id: String, in size: CGSize) -> CGPoint? {
        guard let unit = positions[id] else { return nil }
        return CGPoint(x: unit.x * size.width, y: unit.y * size.height)
    }

    private func radius(_ node: RelationsSnapshot.Node) -> CGFloat {
        min(8 + CGFloat(node.degree) * 1.5, 18)
    }

    private var graph: some View {
        GeometryReader { proxy in
            Canvas { context, size in
                for edge in snapshot.edges {
                    guard let from = point(edge.from, in: size), let to = point(edge.to, in: size) else { continue }
                    var path = Path()
                    path.move(to: from)
                    path.addLine(to: to)
                    context.stroke(path, with: .color(edge.kind.color.opacity(0.75)),
                                   style: StrokeStyle(lineWidth: min(1.5 + CGFloat(edge.weight) * 0.5, 5), dash: edge.kind == .enemy ? [6, 4] : []))
                    if edge.kind.isDirected {
                        arrow(context, from: from, to: to, color: edge.kind.color)
                    }
                    if !edge.label.isEmpty {
                        let middle = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
                        context.draw(Text(edge.label).font(.caption2).foregroundColor(.secondary), at: middle)
                    }
                }
                for node in snapshot.nodes {
                    guard let center = point(node.id, in: size) else { continue }
                    let r = radius(node)
                    let circle = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                    context.fill(circle, with: .color(.accentColor.opacity(0.85)))
                    context.stroke(circle, with: .color(.primary.opacity(0.35)), lineWidth: 1)
                    context.draw(Text(node.name).font(.caption.weight(.medium)), at: CGPoint(x: center.x, y: center.y + r + 9))
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in
                selected = nearest(to: tap.location, in: proxy.size)
            })
            .accessibilityRepresentation {
                List(snapshot.nodes) { node in
                    Button(node.name) { selected = node }
                }
            }
        }
        .padding(.horizontal, 8)
    }

    /// Ближайший узел в пределах пальца — кружки мелкие, промахиваться не должно быть больно.
    private func nearest(to location: CGPoint, in size: CGSize) -> RelationsSnapshot.Node? {
        let hit = snapshot.nodes.compactMap { node -> (RelationsSnapshot.Node, CGFloat)? in
            guard let center = point(node.id, in: size) else { return nil }
            return (node, hypot(center.x - location.x, center.y - location.y))
        }.min { $0.1 < $1.1 }
        guard let hit, hit.1 <= max(radius(hit.0) + 16, 28) else { return nil }
        return hit.0
    }

    private func arrow(_ context: GraphicsContext, from: CGPoint, to: CGPoint, color: Color) {
        let angle = atan2(to.y - from.y, to.x - from.x)
        let tip = CGPoint(x: to.x - cos(angle) * 20, y: to.y - sin(angle) * 20)
        var path = Path()
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x - cos(angle - 0.4) * 9, y: tip.y - sin(angle - 0.4) * 9))
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x - cos(angle + 0.4) * 9, y: tip.y - sin(angle + 0.4) * 9))
        context.stroke(path, with: .color(color), lineWidth: 2)
    }

    private var legend: some View {
        let kinds = RelationKind.allCases.filter { kind in snapshot.edges.contains { $0.kind == kind } }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(kinds, id: \.self) { kind in
                    HStack(spacing: 4) {
                        Circle().fill(kind.color).frame(width: 8, height: 8)
                        Text(kind.title).font(.caption)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 22)
    }
}

/// Карточка персонажа: то же, что «Кто это?» (первое упоминание, все места),
/// и его связи на этом месте книги.
struct NodeCard: View {
    let node: RelationsSnapshot.Node
    let snapshot: RelationsSnapshot
    let model: ReaderViewModel
    let onClose: () -> Void
    let onFind: ((String) -> Void)?

    @State private var mentions: ReaderViewModel.Mentions?

    private var links: [(other: String, text: String)] {
        let names = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.id, $0.name) })
        return snapshot.edges.compactMap { edge in
            let other: String
            if edge.from == node.id { other = edge.to } else if edge.to == node.id { other = edge.from } else { return nil }
            guard let name = names[other] else { return nil }
            let label = edge.label.isEmpty ? edge.kind.title : edge.label
            return (name, "\(name) — \(label)")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let mentions {
                    MentionCard(
                        name: node.name, first: mentions.first, count: mentions.count, isTruncated: mentions.isTruncated,
                        chapterTitle: mentions.first.map { model.title(forSpineIndex: $0.spineIndex) },
                        onGo: {
                            onClose()
                            if let hit = mentions.first { Task { await model.go(to: hit) } }
                        },
                        onAll: {
                            onClose()
                            model.showAllMentions(mentions)
                            onFind?(mentions.query)
                        }
                    )
                } else {
                    Text(node.name).font(.headline).padding(16)
                }
                if !links.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Связи").font(.caption).foregroundStyle(.secondary)
                        ForEach(links, id: \.text) { Text($0.text).font(.callout) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(minWidth: 280, idealWidth: 340, maxWidth: 400, minHeight: 160, idealHeight: 260)
        .task { mentions = await model.mentions(of: node.name) }
    }
}

// MARK: - Лента событий

struct RelationsTimeline: View {
    let snapshot: RelationsSnapshot
    let chapterTitle: (Int) -> String

    private var chapters: [(spine: Int, events: [EventFact])] {
        Dictionary(grouping: snapshot.events, by: \.spine).map { (spine: $0.key, events: $0.value) }.sorted { $0.spine < $1.spine }
    }

    var body: some View {
        if snapshot.events.isEmpty {
            ContentUnavailableView(
                "Событий пока нет", systemImage: "list.bullet.below.rectangle",
                description: Text("Лента пополняется по ходу чтения: ключевые события глав, которые вы уже прочитали."))
        } else {
            List {
                ForEach(chapters, id: \.spine) { chapter in
                    Section(chapterTitle(chapter.spine)) {
                        ForEach(chapter.events) { Text($0.text) }
                    }
                }
            }
        }
    }
}
