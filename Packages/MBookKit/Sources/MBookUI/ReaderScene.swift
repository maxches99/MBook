#if canImport(UIKit)
import MBookDomain
import MBookLibrary
import MBookTypeset
import SwiftUI

/// Полноэкранная читалка: страница на UIKit, панели и листы — SwiftUI.
public struct ReaderScene: View {
    @State private var model: ReaderViewModel
    @State private var showsChrome = false
    @State private var showsTOC = false
    @State private var showsTypography = false
    @State private var showsSearch = false
    @State private var sliderValue: Double = 0
    @State private var isDraggingSlider = false
    @Environment(\.dismiss) private var dismiss

    private let settingsStore: ReaderSettingsStore

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, settingsStore: ReaderSettingsStore) {
        self.settingsStore = settingsStore
        _model = State(wrappedValue: ReaderViewModel(
            record: record, document: document, store: store, settings: settingsStore.settings
        ))
    }

    public var body: some View {
        ZStack {
            Color(cgColor: model.settings.theme.background).ignoresSafeArea()

            PageHostView(
                model: model,
                onToggleChrome: { withAnimation(.easeOut(duration: 0.18)) { showsChrome.toggle() } },
                onFind: { showsSearch = true }
            )
            .ignoresSafeArea()

            if let message = model.errorMessage {
                ContentUnavailableView("Не открывается", systemImage: "exclamationmark.triangle", description: Text(message))
            }

            if showsChrome {
                chrome
            }
            bottomOverlays
        }
        .statusBarHidden(!showsChrome)
        .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        .persistentSystemOverlays(showsChrome ? .automatic : .hidden)
        .sheet(isPresented: $showsTOC) {
            TOCView(entries: model.toc, currentSpineIndex: model.position.spineIndex) { entry in
                showsTOC = false
                Task { await model.go(to: entry) }
            }
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsSearch) {
            SearchView(model: model) { hit in
                showsSearch = false
                withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                Task { await model.go(to: hit) }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsTypography) {
            TypographyView(settings: Binding(
                get: { settingsStore.settings },
                set: { settingsStore.settings = $0 }
            ))
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .onChange(of: settingsStore.settings) { _, new in model.settings = new }
        .onChange(of: model.progression) { _, new in
            if !isDraggingSlider { sliderValue = new }
        }
        .task { sliderValue = model.progression }
        .onDisappear { Task { await model.saveNow() } }
    }

    private var chrome: some View {
        VStack {
            HStack(spacing: 12) {
                Button {
                    Task { await model.saveNow() }
                    dismiss()
                } label: {
                    Label("Библиотека", systemImage: "chevron.left")
                        .labelStyle(.iconOnly)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(model.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { showsSearch = true } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("Поиск по книге")
                Button { showsTOC = true } label: { Image(systemName: "list.bullet") }
                Button { showsTypography = true } label: { Image(systemName: "textformat.size") }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Spacer()

            VStack(spacing: 6) {
                Slider(
                    value: $sliderValue,
                    in: 0...1,
                    onEditingChanged: { editing in
                        isDraggingSlider = editing
                        if !editing { Task { await model.go(toProgression: sliderValue) } }
                    }
                )
                HStack {
                    Text("\(Int(sliderValue * 100)) %")
                    Spacer()
                    Text(model.pageLabel)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .transition(.opacity)
    }

    /// Плашки поверх страницы: возврат после перехода по ссылке и навигация по поиску.
    /// При открытых панелях поднимаются над нижней панелью.
    private var bottomOverlays: some View {
        VStack(spacing: 10) {
            Spacer()
            if let entry = model.backStack.last {
                backCapsule(entry)
            }
            if !showsChrome, model.currentHitIndex != nil, !model.searchHits.isEmpty {
                searchCapsule
            }
        }
        .padding(.bottom, showsChrome ? 104 : 24)
        .animation(.easeOut(duration: 0.18), value: model.backStack.count)
    }

    /// «‹ Назад · Глава 3, стр. 12» — как в бумажной книге палец в прежнем месте.
    private func backCapsule(_ entry: ReaderViewModel.BackEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.goBack() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                    Text("Назад · \(entry.chapterTitle), стр. \(entry.page)")
                        .lineLimit(1)
                }
            }
            .accessibilityLabel("Вернуться: \(entry.chapterTitle), страница \(entry.page)")

            Divider().frame(height: 18)

            Button { model.dismissBack() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Не возвращаться")
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 24)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Плашка «‹ 3 из 17 ›» после перехода к найденному.
    private var searchCapsule: some View {
        VStack {
            HStack(spacing: 16) {
                Button {
                    Task { await model.goToAdjacentHit(forward: false) }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled((model.currentHitIndex ?? 0) == 0)
                .accessibilityLabel("Предыдущее совпадение")

                Button { showsSearch = true } label: {
                    Text("\((model.currentHitIndex ?? 0) + 1) из \(model.searchHits.count)\(model.searchIsTruncated ? "+" : "")")
                        .monospacedDigit()
                }
                .accessibilityLabel("Результаты поиска")

                Button {
                    Task { await model.goToAdjacentHit(forward: true) }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled((model.currentHitIndex ?? 0) >= model.searchHits.count - 1)
                .accessibilityLabel("Следующее совпадение")

                Divider().frame(height: 18)

                Button { model.clearSearch() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Закрыть поиск")
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
        }
        .transition(.opacity)
    }
}

struct PageHostView: UIViewControllerRepresentable {
    let model: ReaderViewModel
    let onToggleChrome: () -> Void
    let onFind: () -> Void

    func makeUIViewController(context: Context) -> ReaderPageController {
        let controller = ReaderPageController(model: model)
        controller.onToggleChrome = onToggleChrome
        controller.onFind = onFind
        return controller
    }

    func updateUIViewController(_ controller: ReaderPageController, context: Context) {
        // Читаем наблюдаемые свойства, чтобы SwiftUI перерисовывал хост при их смене.
        _ = model.position
        _ = model.settings
        _ = model.isLoading
        _ = model.highlight
        controller.refresh()
    }
}

struct TOCView: View {
    let entries: [TOCEntry]
    let currentSpineIndex: Int
    let onSelect: (TOCEntry) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                ForEach(flatten(entries), id: \.id) { entry in
                    Button {
                        onSelect(entry)
                    } label: {
                        HStack {
                            Text(entry.title.isEmpty ? "Без названия" : entry.title)
                                .padding(.leading, CGFloat(entry.level) * 14)
                                .foregroundStyle(entry.spineIndex == currentSpineIndex ? Color.accentColor : .primary)
                            Spacer()
                            if entry.spineIndex == currentSpineIndex {
                                Image(systemName: "book").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
            // В длинном оглавлении текущая глава не должна искаться вручную.
            .onAppear {
                if let current = flatten(entries).last(where: { $0.spineIndex <= currentSpineIndex }) {
                    proxy.scrollTo(current.id, anchor: .center)
                }
            }
            }
            .navigationTitle("Оглавление")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }

    private func flatten(_ entries: [TOCEntry]) -> [TOCEntry] {
        entries.flatMap { [$0] + flatten($0.children) }
    }
}

struct TypographyView: View {
    @Binding var settings: ReaderSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Шрифт") {
                    Picker("Гарнитура", selection: $settings.fontFamily) {
                        ForEach(ReaderSettings.availableFonts, id: \.self) { Text($0).tag($0) }
                    }
                    Stepper("Кегль: \(Int(settings.fontSize))", value: $settings.fontSize, in: 12...34, step: 1)
                    Stepper(
                        "Интерлиньяж: \(String(format: "%.1f", settings.lineHeightMultiple))",
                        value: $settings.lineHeightMultiple, in: 1.0...2.2, step: 0.1
                    )
                    Stepper("Поля: \(Int(settings.horizontalMargin))", value: $settings.horizontalMargin, in: 8...64, step: 2)
                }

                Section("Набор") {
                    Toggle("Выключка по формату", isOn: $settings.justified)
                    Toggle("Переносы", isOn: $settings.hyphenation)
                    Toggle("Уважать оформление книги", isOn: $settings.respectBookStyles)
                }

                Section("Тема") {
                    Picker("Тема", selection: $settings.theme) {
                        ForEach(ReaderTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Листание", selection: $settings.transition) {
                        ForEach(PageTransition.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("Оформление")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }
}
#endif
