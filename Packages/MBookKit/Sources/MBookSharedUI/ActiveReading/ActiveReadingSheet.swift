import MBookLibrary
import MBookReader
import SwiftUI

/// «Активное чтение» книги (ADR-110): тумблер, вопросы по прочитанным главам,
/// карта аргументов (глава и сводка по книге), повторение и статистика понимания.
public struct ActiveReadingSheet: View {
    public enum Tab: String, CaseIterable, Identifiable, Sendable {
        case questions, map, review
        public var id: String { rawValue }
        var title: String {
            switch self {
            case .questions: String(localized: "Вопросы")
            case .map: String(localized: "Карта аргументов")
            case .review: String(localized: "Повторение")
            }
        }
    }

    let controller: ActiveReadingController
    let onClose: () -> Void
    /// Перейти к месту в тексте: лист закрывается, страница открывается на абзаце.
    let onShow: (TextAnchor) -> Void
    @State private var tab: Tab

    public init(controller: ActiveReadingController, tab: Tab = .questions, onClose: @escaping () -> Void,
                onShow: @escaping (TextAnchor) -> Void) {
        self.controller = controller
        self.onClose = onClose
        self.onShow = onShow
        _tab = State(initialValue: tab)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if controller.isOn {
                    Picker("Раздел", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    switch tab {
                    case .questions: questions
                    case .map: ArgumentMapPanel(controller: controller, onShow: onShow)
                    case .review: review
                    }
                } else {
                    intro
                }
            }
            .navigationTitle("Активное чтение")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть", action: onClose) }
                if controller.isOn, !controller.state.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: controller.markdown(), subject: Text(controller.reader.title),
                                  preview: SharePreview(String(localized: "Вопросы и карта аргументов"))) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Экспорт в Markdown")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 600)
        #endif
        .task { if !controller.isLoaded { await controller.load() } }
    }

    // MARK: - Выключено

    private var intro: some View {
        List {
            Section {
                Toggle("Активное чтение для этой книги", isOn: Binding(get: { controller.isOn }, set: { controller.setEnabled($0) }))
            } footer: {
                Text("Для нон-фикшна: в конце главы — три вопроса по ней (факт, связь, применение), ответ текстом или голосом; карта аргументов главы; то, что не далось, вернётся на повторение через день и через неделю. Всё делает модель на устройстве и только по прочитанным главам. Вопросы можно пропускать.")
            }
            if !controller.availability.isAvailable {
                Section {
                    Label(controller.availability.message, systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Вопросы

    private var questions: some View {
        List {
            Section {
                Toggle("Активное чтение для этой книги", isOn: Binding(get: { controller.isOn }, set: { controller.setEnabled($0) }))
                if !controller.availability.isAvailable {
                    Label(controller.availability.message, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = controller.lastError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
            StatsSection(stats: controller.stats)
            Section {
                let spines = controller.readSpines.filter { spine in
                    controller.state.chapter(spine) != nil || (controller.reader.spineSizes.indices.contains(spine)
                        && controller.reader.spineSizes[spine] >= ChapterCompletion.minimumLength)
                }
                if spines.isEmpty {
                    Text("Вопросы появятся, когда дочитаете первую главу.")
                        .foregroundStyle(.secondary)
                }
                ForEach(spines.reversed(), id: \.self) { spine in
                    chapterRow(spine)
                }
            } header: {
                Text("Прочитанные главы")
            }
        }
    }

    private func chapterRow(_ spine: Int) -> some View {
        let chapter = controller.state.chapter(spine)
        let title = chapter?.title ?? controller.title(spine)
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(2)
                if let chapter, !chapter.questions.isEmpty {
                    let answered = chapter.questions.filter(\.isAnswered)
                    HStack(spacing: 4) {
                        ForEach(chapter.questions) { record in
                            Image(systemName: record.firstVerdict?.symbol ?? (record.skipped ? "minus.circle" : "circle"))
                                .foregroundStyle(record.firstVerdict?.color ?? .secondary)
                                .font(.caption)
                        }
                        Text(answered.isEmpty ? String(localized: "не отвечали") : String(localized: "ответов: \(answered.count)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if controller.preparing.contains(spine) {
                ProgressView().controlSize(.small)
            } else {
                Button(chapter?.questions.contains(where: \.isOpen) == false ? String(localized: "Ещё раз") : String(localized: "Проверь себя")) {
                    controller.openQuiz(spine)
                    onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!controller.availability.isAvailable && chapter == nil)
            }
        }
    }

    // MARK: - Повторение

    private var review: some View {
        let due = controller.due
        let pending = controller.state.records.filter { $0.card != nil && !due.map(\.id).contains($0.id) }
            .sorted { ($0.card?.due ?? .distantFuture) < ($1.card?.due ?? .distantFuture) }
        return List {
            Section {
                if due.isEmpty {
                    Text("На сегодня повторять нечего.")
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        controller.openReview()
                        onClose()
                    } label: {
                        Label("Повторить: \(due.count)", systemImage: "arrow.counterclockwise")
                    }
                }
            } footer: {
                Text("Вопросы, на которые ответили неверно или частично, возвращаются через день, потом через неделю и реже. Ответили верно — интервал растёт.")
            }
            StatsSection(stats: controller.stats)
            if !pending.isEmpty {
                Section("Впереди") {
                    ForEach(pending) { record in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.question.text).lineLimit(3)
                            if let date = record.card?.due {
                                Text(date.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { onShow(record.question.anchor) }
                    }
                }
            }
        }
    }
}

/// Понимание по книге: доля, разбивка, слабый тип вопросов.
struct StatsSection: View {
    let stats: ComprehensionStats

    var body: some View {
        if let score = stats.score {
            Section {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(Int((score * 100).rounded()))%")
                        .font(.title2.weight(.semibold).monospacedDigit())
                    Text("понимание по первым ответам")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Gauge(value: score) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .tint(score >= 0.75 ? .green : score >= 0.5 ? .orange : .red)
                HStack(spacing: 14) {
                    Label("\(stats.correct)", systemImage: QuizVerdict.correct.symbol).foregroundStyle(QuizVerdict.correct.color)
                    Label("\(stats.partial)", systemImage: QuizVerdict.partial.symbol).foregroundStyle(QuizVerdict.partial.color)
                    Label("\(stats.wrong)", systemImage: QuizVerdict.wrong.symbol).foregroundStyle(QuizVerdict.wrong.color)
                    Spacer()
                    if stats.inReview > 0 || stats.mastered > 0 {
                        Text("в повторении \(stats.inReview) · усвоено \(stats.mastered)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout.monospacedDigit())
                if let weak = stats.weakestKind {
                    Text("Труднее всего даются вопросы типа «\(weak.title)».")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Понимание")
            }
        }
    }
}
