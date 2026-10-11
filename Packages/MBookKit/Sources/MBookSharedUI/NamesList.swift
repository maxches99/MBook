import MBookTypeset
import SwiftUI

/// Вкладка «Имена»: персонажи и места книги по частоте, первое упоминание,
/// переход и все упоминания.
public struct NamesList: View {
    let load: () async -> [NameIndex.Entry]
    let chapterTitle: (Int) -> String
    let onGo: (NameIndex.Entry) -> Void
    let onAll: (NameIndex.Entry) -> Void
    /// «Атлас книги»: места из этого списка на карте (ADR-101).
    let onAtlas: (() -> Void)?

    @State private var names: [NameIndex.Entry]?
    @State private var filter = ""

    public init(
        load: @escaping () async -> [NameIndex.Entry],
        chapterTitle: @escaping (Int) -> String,
        onGo: @escaping (NameIndex.Entry) -> Void,
        onAll: @escaping (NameIndex.Entry) -> Void,
        onAtlas: (() -> Void)? = nil
    ) {
        self.load = load
        self.chapterTitle = chapterTitle
        self.onGo = onGo
        self.onAll = onAll
        self.onAtlas = onAtlas
    }

    private var visible: [NameIndex.Entry] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard let names else { return [] }
        return query.isEmpty ? names : names.filter { $0.name.localizedStandardContains(query) }
    }

    public var body: some View {
        Group {
            if let names {
                if names.isEmpty {
                    ContentUnavailableView("Имён не нашлось", systemImage: "person.2",
                                           description: Text("В книге нет слов, которые пишутся с заглавной посреди фразы."))
                } else {
                    List {
                        if let onAtlas {
                            Button(action: onAtlas) {
                                Label("Атлас книги: места на карте", systemImage: "map")
                            }
                        }
                        TextField("Найти имя", text: $filter)
                        ForEach(visible) { entry in
                            HStack {
                                Button { onGo(entry) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name).foregroundStyle(.primary)
                                        Text("Впервые — \(chapterTitle(entry.firstSpine))")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button("\(entry.count)") { onAll(entry) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .monospacedDigit()
                                    .accessibilityLabel("Все упоминания: \(entry.count)")
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Читаю книгу целиком…").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { if names == nil { names = await load() } }
    }
}
