import MBookLibrary
import MBookReader
import SwiftUI

/// Карта аргументов (ADR-110): глава — дерево «тезис → доводы → примеры и данные,
/// контраргументы», каждый узел ведёт к своему абзацу; книга — сводка по главам.
/// Только прочитанные главы.
public struct ArgumentMapPanel: View {
    let controller: ActiveReadingController
    let onShow: (TextAnchor) -> Void
    /// nil — вся книга.
    @State private var selected: Int?
    @State private var didPick = false

    public init(controller: ActiveReadingController, onShow: @escaping (TextAnchor) -> Void) {
        self.controller = controller
        self.onShow = onShow
    }

    public var body: some View {
        let spines = controller.readSpines
        List {
            Section {
                Picker("Глава", selection: $selected) {
                    Text("Вся книга").tag(Int?.none)
                    ForEach(spines.reversed(), id: \.self) { spine in
                        Text(controller.title(spine)).tag(Int?.some(spine))
                    }
                }
            }
            if let selected {
                chapter(selected)
            } else {
                book
            }
        }
        .onAppear {
            // По умолчанию — последняя прочитанная глава с картой.
            guard !didPick else { return }
            didPick = true
            selected = controller.visibleMaps.last { !$0.isEmpty }?.spine ?? spines.last
        }
    }

    @ViewBuilder
    private func chapter(_ spine: Int) -> some View {
        if let map = controller.visibleMaps.first(where: { $0.spine == spine }) {
            if let thesis = map.thesis {
                Section {
                    ArgumentNodeRows(node: thesis, depth: 0, onShow: onShow)
                } footer: {
                    Text("Карту составила модель на устройстве по тексту главы; нажмите на пункт, чтобы открыть его место в книге.")
                }
            } else {
                Section {
                    Text("Модель не нашла в этой главе доводов: похоже, это рассказ, вступление или справка.")
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Section {
                if controller.building.contains(spine) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Составляю карту главы…").foregroundStyle(.secondary)
                    }
                } else if controller.availability.isAvailable {
                    Button {
                        controller.buildMap(spine)
                    } label: {
                        Label("Составить карту главы", systemImage: "list.bullet.indent")
                    }
                } else {
                    Text(controller.availability.message).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var book: some View {
        let summary = BookArgumentSummary(maps: controller.visibleMaps)
        return Section {
            if summary.rows.isEmpty {
                Text("Сводка появится, когда будут карты дочитанных глав.")
                    .foregroundStyle(.secondary)
            }
            ForEach(summary.rows) { row in
                Button {
                    selected = row.spine
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.title).font(.subheadline.weight(.semibold))
                        if let thesis = row.thesis {
                            Text(thesis).font(.callout)
                            Text("доводов \(row.arguments) · примеров и данных \(row.evidence) · контраргументов \(row.counters)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("без доводов").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("По главам")
        }
    }
}

/// Узел и его потомки — строками с отступом: так дерево читается и на iPhone.
struct ArgumentNodeRows: View {
    let node: ArgumentNode
    let depth: Int
    let onShow: (TextAnchor) -> Void

    var body: some View {
        Button {
            onShow(node.anchor)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: node.kind.symbol)
                    .foregroundStyle(node.kind.color)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.kind.title.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(node.kind.color)
                    Text(node.text)
                        .font(node.kind == .thesis ? .body.weight(.semibold) : .callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(depth) * 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Открыть место в книге")
        ForEach(node.children) { child in
            ArgumentNodeRows(node: child, depth: depth + 1, onShow: onShow)
        }
    }
}

extension ArgumentNode.Kind {
    var symbol: String {
        switch self {
        case .thesis: "lightbulb"
        case .argument: "arrow.right.circle"
        case .example: "text.quote"
        case .data: "chart.bar"
        case .counter: "arrow.uturn.left.circle"
        }
    }

    var color: Color {
        switch self {
        case .thesis: .accentColor
        case .argument: .blue
        case .example: .teal
        case .data: .purple
        case .counter: .orange
        }
    }
}
