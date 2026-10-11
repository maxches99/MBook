import MapKit
import MBookReader
import MBookTypeset
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// «Атлас книги» (ADR-101): места на карте мира, рисунок-карта из книги или
/// схема мест; маршрут персонажа; только до самого дальнего прочитанного места.
public struct AtlasSheet: View {
    let controller: AtlasController
    let onClose: () -> Void

    enum Tab: String, CaseIterable, Identifiable {
        case world, image, scheme
        var id: String { rawValue }
        var title: String {
            switch self {
            case .world: String(localized: "Карта")
            case .image: String(localized: "Рисунок")
            case .scheme: String(localized: "Схема")
            }
        }
    }

    @State private var tab: Tab?
    @State private var selected: AtlasPlace?
    @State private var placing: String?
    @State private var showsPlaces = false
    @State private var confirmsEverything = false

    public init(controller: AtlasController, onClose: @escaping () -> Void) {
        self.controller = controller
        self.onClose = onClose
    }

    private var tabs: [Tab] {
        controller.mapImage == nil ? [.world, .scheme] : Tab.allCases
    }

    /// Вымышленный мир — рисунок из книги, если он есть, иначе схема; реальный — карта.
    private var preferredTab: Tab {
        guard controller.isFictional else { return .world }
        return controller.mapImage == nil ? .scheme : .image
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Вид", selection: Binding(get: { tab ?? preferredTab }, set: { tab = $0 })) {
                    ForEach(tabs) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                status
                if let placing {
                    HStack {
                        Text("Коснитесь карты, где «\(controller.name(of: placing))»").font(.callout)
                        Spacer()
                        Button("Отмена") { self.placing = nil }.buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                content
                footer
            }
            .navigationTitle("Атлас книги")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово", action: onClose) }
                ToolbarItemGroup(placement: .primaryAction) {
                    characterMenu
                    Button {
                        if controller.showsEverything { controller.showsEverything = false } else { confirmsEverything = true }
                    } label: {
                        Image(systemName: controller.showsEverything ? "eye.slash" : "eye")
                    }
                    .help(controller.showsEverything ? String(localized: "Только прочитанное") : String(localized: "Показать всё"))
                    .accessibilityLabel(controller.showsEverything ? String(localized: "Только прочитанное") : String(localized: "Показать всё"))
                    Button { showsPlaces = true } label: { Image(systemName: "list.bullet") }
                        .help("Места")
                        .accessibilityLabel("Места")
                }
            }
            .confirmationDialog("Показать все места книги?", isPresented: $confirmsEverything, titleVisibility: .visible) {
                Button("Показать всё", role: .destructive) { controller.showsEverything = true }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Атлас покажет места и пути персонажей дальше того, что вы прочитали. Это спойлеры.")
            }
            .sheet(item: $selected) { place in
                AtlasPlaceSheet(controller: controller, place: place, onPlace: {
                    selected = nil
                    if tab == nil { tab = preferredTab }
                    if tab == .scheme { tab = controller.mapImage == nil ? .world : .image }
                    placing = place.key
                }, onGo: { hit in
                    selected = nil
                    onClose()
                    Task { await controller.go(to: hit) }
                })
            }
            .sheet(isPresented: $showsPlaces) {
                AtlasPlacesList(controller: controller, onSelect: { place in
                    showsPlaces = false
                    selected = place
                })
            }
        }
        #if os(macOS)
        .frame(minWidth: 620, idealWidth: 820, minHeight: 560, idealHeight: 720)
        #endif
        .task { await controller.open() }
        .onDisappear { controller.showsEverything = false }
    }

    @ViewBuilder
    private var content: some View {
        if controller.visiblePlaces.isEmpty, !controller.isWorking {
            ContentUnavailableView(
                "Мест пока нет", systemImage: "map",
                description: Text(controller.places.isEmpty
                    ? String(localized: "В книге не нашлось названий, похожих на места. Место можно добавить вручную — кнопка «Места».")
                    : String(localized: "Места появляются по ходу чтения — когда вы до них дошли.")))
        } else {
            switch tab ?? preferredTab {
            case .world: AtlasWorldMap(controller: controller, placing: $placing, onSelect: { selected = $0 })
            case .image:
                if let image = controller.mapImage {
                    AtlasImageMap(controller: controller, image: image, placing: $placing, onSelect: { selected = $0 })
                } else {
                    AtlasScheme(controller: controller, onSelect: { selected = $0 })
                }
            case .scheme: AtlasScheme(controller: controller, onSelect: { selected = $0 })
            }
        }
    }

    private var characterMenu: some View {
        Menu {
            Picker("Маршрут", selection: Binding(get: { controller.character }, set: { controller.character = $0 })) {
                Text("Без маршрута").tag(String?.none)
                ForEach(controller.visibleCharacters) { entry in
                    Text(entry.name).tag(Optional(AtlasPlace.key(entry)))
                }
            }
        } label: {
            Image(systemName: controller.character == nil ? "figure.walk" : "figure.walk.motion")
        }
        .help("Маршрут персонажа")
        .accessibilityLabel("Маршрут персонажа")
    }

    @ViewBuilder
    private var status: some View {
        switch controller.phase {
        case .reading:
            statusLine(String(localized: "Читаю книгу и ищу места…"), fraction: nil)
        case .locating(let done, let total) where total > 0:
            statusLine(String(localized: "Ищу места на карте: \(done) из \(total)"), fraction: Double(done) / Double(total))
        case .ready where controller.isOffline:
            HStack {
                Text("Нет сети — часть мест не найдена.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Ещё раз") { controller.start() }.buttonStyle(.borderless).font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        default:
            EmptyView()
        }
    }

    private func statusLine(_ text: String, fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction { ProgressView(value: fraction) } else { ProgressView() }
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var footer: some View {
        Group {
            if controller.showsEverything {
                Label("Показано всё — и то, до чего вы ещё не дочитали.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Text("Только прочитанное — до самого дальнего места, где вы были. Точки ищет геокодер Apple по названиям; он может ошибаться — точку можно поправить.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Маршрут

extension AtlasController {
    /// Остановки маршрута с местом, которому есть точка, — по порядку.
    func routePoints<Point>(_ point: (AtlasPlace) -> Point?) -> [(stop: AtlasRoute.Stop, point: Point)] {
        let byKey = Dictionary(visiblePlaces.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return route.compactMap { stop in
            guard let place = byKey[stop.place], let point = point(place) else { return nil }
            return (stop, point)
        }
    }

    /// Подпись отметки на маршруте: глава первой встречи, коротко.
    func routeMark(_ stop: AtlasRoute.Stop) -> String {
        let title = chapterTitle(stop.position.spine)
        return title.count > 22 ? String(title.prefix(21)) + "…" : title
    }
}

// MARK: - Карта мира

struct AtlasWorldMap: View {
    let controller: AtlasController
    @Binding var placing: String?
    let onSelect: (AtlasPlace) -> Void

    @State private var camera: MapCameraPosition = .automatic

    private func coordinate(_ place: AtlasPlace) -> CLLocationCoordinate2D? {
        place.coordinate.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
    }

    var body: some View {
        let route = controller.routePoints(coordinate)
        MapReader { proxy in
            Map(position: $camera) {
                ForEach(controller.locatedPlaces) { place in
                    if let coordinate = coordinate(place) {
                        Annotation(place.name, coordinate: coordinate) {
                            Circle()
                                .fill(place.isManual ? Color.purple : Color.accentColor)
                                .frame(width: 14, height: 14)
                                .overlay(Circle().stroke(.white, lineWidth: 2))
                                .contentShape(Circle().inset(by: -10))
                                .onTapGesture { onSelect(place) }
                                .accessibilityLabel(place.name)
                                .accessibilityAddTraits(.isButton)
                        }
                    }
                }
                if route.count >= 2 {
                    MapPolyline(coordinates: route.map(\.point)).stroke(.orange, lineWidth: 3)
                }
                ForEach(Array(route.prefix(120).enumerated()), id: \.offset) { index, item in
                    Annotation("", coordinate: item.point, anchor: .bottom) {
                        Text("\(index + 1). \(controller.routeMark(item.stop))")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.orange.opacity(0.9)))
                            .foregroundStyle(.white)
                            .offset(y: -12)
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .onTapGesture { location in
                guard let key = placing, let point = proxy.convert(location, from: .local) else { return }
                placing = nil
                Task { await controller.pin(key, at: AtlasCoordinate(latitude: point.latitude, longitude: point.longitude)) }
            }
        }
        .overlay(alignment: .bottomLeading) {
            let unlocated = controller.visiblePlaces.count - controller.locatedPlaces.count
            if unlocated > 0 {
                Text("Без точки: \(unlocated)")
                    .font(.caption2)
                    .padding(6)
                    .background(.thinMaterial, in: Capsule())
                    .padding(8)
            }
        }
    }
}

// MARK: - Рисунок-карта из книги

struct AtlasImageMap: View {
    let controller: AtlasController
    let image: AtlasMapImage.Candidate
    @Binding var placing: String?
    let onSelect: (AtlasPlace) -> Void

    @State private var loaded: (image: Image, size: CGSize)?
    @State private var failed = false

    private var unplaced: [AtlasPlace] { controller.visiblePlaces.filter { $0.imagePoint == nil } }

    var body: some View {
        VStack(spacing: 6) {
            if let loaded {
                GeometryReader { proxy in
                    let frame = fitted(loaded.size, in: proxy.size)
                    ZStack(alignment: .topLeading) {
                        loaded.image.resizable().frame(width: frame.width, height: frame.height).position(x: frame.midX, y: frame.midY)
                        route(in: frame)
                        ForEach(controller.visiblePlaces.filter { $0.imagePoint != nil }) { place in
                            if let point = place.imagePoint {
                                pin(place).position(x: frame.minX + point.x * frame.width, y: frame.minY + point.y * frame.height)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        guard let key = placing, frame.contains(location) else { return }
                        placing = nil
                        let point = AtlasImagePoint(x: (location.x - frame.minX) / frame.width, y: (location.y - frame.minY) / frame.height)
                        Task { await controller.place(key, onImageAt: point) }
                    }
                }
                if !unplaced.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Text("Расставить:").font(.caption).foregroundStyle(.secondary)
                            ForEach(unplaced) { place in
                                Button(place.name) { placing = place.key }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .tint(placing == place.key ? .orange : nil)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            } else if failed {
                ContentUnavailableView("Рисунок не открылся", systemImage: "photo")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let caption = image.caption {
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .task(id: image.resource) { await load() }
    }

    private func pin(_ place: AtlasPlace) -> some View {
        VStack(spacing: 1) {
            Circle().fill(Color.accentColor).frame(width: 12, height: 12).overlay(Circle().stroke(.white, lineWidth: 2))
            Text(place.name).font(.caption2.weight(.semibold)).padding(.horizontal, 3)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 3))
        }
        .onTapGesture { onSelect(place) }
        .accessibilityLabel(place.name)
        .accessibilityAddTraits(.isButton)
    }

    private func route(in frame: CGRect) -> some View {
        let points = controller.routePoints { place in
            place.imagePoint.map { CGPoint(x: frame.minX + $0.x * frame.width, y: frame.minY + $0.y * frame.height) }
        }.map(\.point)
        return Path { path in
            guard let first = points.first else { return }
            path.move(to: first)
            points.dropFirst().forEach { path.addLine(to: $0) }
        }
        .stroke(.orange, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
    }

    private func fitted(_ size: CGSize, in bounds: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: bounds) }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fit = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (bounds.width - fit.width) / 2, y: (bounds.height - fit.height) / 2, width: fit.width, height: fit.height)
    }

    private func load() async {
        guard let data = await controller.imageData(image.resource) else {
            failed = true
            return
        }
        #if canImport(UIKit)
        if let picture = UIImage(data: data) { loaded = (Image(uiImage: picture), picture.size) } else { failed = true }
        #else
        if let picture = NSImage(data: data) { loaded = (Image(nsImage: picture), picture.size) } else { failed = true }
        #endif
    }
}

// MARK: - Схема

/// Схема мест в стиле графа связей: места — узлы, переходы — рёбра, маршрут — оранжевым.
struct AtlasScheme: View {
    let controller: AtlasController
    let onSelect: (AtlasPlace) -> Void

    @State private var positions: [String: CGPoint] = [:]

    private var places: [AtlasPlace] { Array(controller.visiblePlaces.prefix(40)) }

    var body: some View {
        if controller.edges.isEmpty, places.count < 2 {
            ContentUnavailableView("Переходов пока нет", systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text("Схема связывает места, которые идут в тексте одно за другим."))
        } else {
            GeometryReader { proxy in
                Canvas { context, size in
                    let routeLegs = Set(zip(controller.route, controller.route.dropFirst()).map { [$0.place, $1.place].sorted().joined(separator: "→") })
                    for edge in controller.edges {
                        guard let from = point(edge.from, in: size), let to = point(edge.to, in: size) else { continue }
                        var path = Path()
                        path.move(to: from)
                        path.addLine(to: to)
                        let onRoute = routeLegs.contains("\(edge.from)→\(edge.to)")
                        context.stroke(path, with: .color(onRoute ? .orange : .secondary.opacity(0.5)),
                                       lineWidth: onRoute ? 4 : min(1 + CGFloat(edge.weight) * 0.4, 4))
                    }
                    let onRoute = Set(controller.route.map(\.place))
                    for place in places {
                        guard let center = point(place.key, in: size) else { continue }
                        let r = min(7 + log(CGFloat(max(place.count, 1))) * 1.5, 16)
                        let circle = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                        context.fill(circle, with: .color(onRoute.contains(place.key) ? .orange : .accentColor.opacity(0.85)))
                        context.stroke(circle, with: .color(.primary.opacity(0.35)), lineWidth: 1)
                        context.draw(Text(place.name).font(.caption.weight(.medium)), at: CGPoint(x: center.x, y: center.y + r + 9))
                    }
                }
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    if let place = nearest(to: tap.location, in: proxy.size) { onSelect(place) }
                })
                .accessibilityRepresentation {
                    List(places) { place in Button(place.name) { onSelect(place) } }
                }
            }
            .padding(.horizontal, 8)
            .task(id: places.map(\.key) + controller.edges.map(\.id)) {
                positions = RelationsLayout.positions(nodes: places.map(\.key),
                                                      edges: controller.edges.map { (from: $0.from, to: $0.to, weight: $0.weight) })
            }
        }
    }

    private func point(_ key: String, in size: CGSize) -> CGPoint? {
        positions[key].map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
    }

    private func nearest(to location: CGPoint, in size: CGSize) -> AtlasPlace? {
        let hit = places.compactMap { place -> (AtlasPlace, CGFloat)? in
            point(place.key, in: size).map { (place, hypot($0.x - location.x, $0.y - location.y)) }
        }.min { $0.1 < $1.1 }
        guard let hit, hit.1 <= 32 else { return nil }
        return hit.0
    }
}

// MARK: - Место: упоминания и правка

struct AtlasPlaceSheet: View {
    let controller: AtlasController
    let place: AtlasPlace
    let onPlace: () -> Void
    let onGo: (SearchHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hits: [SearchHit]?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let label = place.label {
                        LabeledContent("На карте", value: label)
                    } else if place.isManual {
                        LabeledContent("На карте", value: String(localized: "точка поставлена вручную"))
                    } else if place.coordinate == nil {
                        Text("На карте мира не найдено.").foregroundStyle(.secondary)
                    }
                    Button(place.coordinate == nil && place.imagePoint == nil ? String(localized: "Поставить точку") : String(localized: "Поправить точку"),
                           systemImage: "mappin.and.ellipse", action: onPlace)
                    if place.isManual || place.imagePoint != nil {
                        Button("Вернуть как было", systemImage: "arrow.uturn.backward") {
                            Task { await controller.reset(place.key) }
                            dismiss()
                        }
                    }
                    Button("Убрать с атласа", systemImage: "eye.slash", role: .destructive) {
                        Task { await controller.hide(place.key) }
                        dismiss()
                    }
                }
                Section(hits.map { String(localized: "Упоминания: \($0.count)") } ?? String(localized: "Упоминания")) {
                    if let hits {
                        ForEach(hits) { hit in
                            Button { onGo(hit) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(controller.chapterTitle(hit.spineIndex)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    Text(highlighted(hit)).font(.callout).foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        ProgressView()
                    }
                }
            }
            .navigationTitle(place.name)
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Готово") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 420, idealHeight: 560)
        #endif
        .task { hits = await controller.mentions(of: place.key) }
    }

    private func highlighted(_ hit: SearchHit) -> AttributedString {
        var text = AttributedString(hit.snippet)
        if let range = Range(hit.highlight, in: hit.snippet), let attributed = Range(range, in: text) {
            text[attributed].font = .callout.weight(.semibold)
        }
        return text
    }
}

/// Все места: поправить, вернуть скрытые, добавить имя из «Имён» как место.
struct AtlasPlacesList: View {
    let controller: AtlasController
    let onSelect: (AtlasPlace) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    private var addable: [NameIndex.Entry] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        return Array(controller.addableNames.filter { $0.name.localizedStandardContains(query) }.prefix(20))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Места") {
                    ForEach(controller.visiblePlaces) { place in
                        Button { onSelect(place) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(place.name).foregroundStyle(.primary)
                                    Text(status(place)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(controller.mentionCount(of: place.key))").monospacedDigit().foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button("Убрать", role: .destructive) { Task { await controller.hide(place.key) } }
                        }
                        .contextMenu {
                            Button("Убрать с атласа", systemImage: "eye.slash", role: .destructive) { Task { await controller.hide(place.key) } }
                        }
                    }
                }
                if !controller.hiddenNames.isEmpty {
                    Section("Убранные") {
                        ForEach(controller.hiddenNames) { entry in
                            HStack {
                                Text(entry.name)
                                Spacer()
                                Button("Вернуть") { Task { await controller.reset(AtlasPlace.key(entry)) } }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
                Section {
                    TextField("Добавить место из «Имён»", text: $filter)
                    ForEach(addable) { entry in
                        Button {
                            filter = ""
                            Task { await controller.addPlace(entry) }
                        } label: {
                            Label(entry.name, systemImage: "plus.circle")
                        }
                    }
                } footer: {
                    Text("Имя, которое по тексту не похоже на место, — например, вымышленный город. Потом поставьте ему точку.")
                }
            }
            .navigationTitle("Места")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Готово") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440, minHeight: 440, idealHeight: 560)
        #endif
    }

    private func status(_ place: AtlasPlace) -> String {
        if place.isManual { return String(localized: "точка вручную") }
        if let label = place.label { return label }
        if place.imagePoint != nil { return String(localized: "на рисунке") }
        return String(localized: "без точки")
    }
}
