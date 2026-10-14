import MBookLibrary
import MBookReader
import MBookTypeset
import SwiftUI

/// «Подобрать вёрстку под меня» в настройках читалки (ADR-106): калибровка для этого
/// устройства и для ночи, ваши наборы, история, пассивная подсказка по обычному чтению.
public struct CalibrationSettingsSection: View {
    @Binding var settings: ReaderSettings
    @State private var calibration = TypographyCalibration.shared
    @State private var running: TypographyContext?
    @State private var hint: PassiveHint?
    @State private var hintDismissed = false

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    private var device: TypographyContext { CalibrationController.deviceContext }

    public var body: some View {
        Section {
            Button {
                running = device
            } label: {
                Label("Подобрать вёрстку под меня", systemImage: "scope")
            }
            Button {
                running = .night
            } label: {
                Label("Подобрать вёрстку на ночь", systemImage: "moon.stars")
            }
            ForEach(TypographyContext.allCases) { context in
                if let set = calibration.set(for: context) {
                    LabeledContent {
                        Text(set.summary).font(.footnote).multilineTextAlignment(.trailing)
                    } label: {
                        Label(context.title, systemImage: context.symbol)
                    }
                    .contextMenu {
                        if context != .night {
                            Button("Применить") { settings = settings.applying(set) }
                        }
                    }
                }
            }
            if calibration.set(for: .night) != nil {
                Toggle("Включать ночной набор", isOn: Binding(
                    get: { calibration.nightEnabled }, set: { calibration.nightEnabled = $0 }
                ))
            }
            if !calibration.history.isEmpty {
                NavigationLink {
                    CalibrationHistoryView(settings: $settings)
                } label: {
                    Label("История калибровок", systemImage: "clock.arrow.circlepath")
                }
            }
            Toggle("Подсказывать по обычному чтению", isOn: Binding(
                get: { calibration.passive },
                set: { calibration.passive = $0; if $0 { calibration.note(settings) } else { hint = nil } }
            ))
            if calibration.passive, let hint, !hintDismissed {
                VStack(alignment: .leading, spacing: 8) {
                    Text(hint.text).font(.footnote)
                    HStack {
                        Button("Применить") {
                            settings = settings.applying(hint.set)
                            hintDismissed = true
                        }
                        Button("Не сейчас") { hintDismissed = true }
                    }
                    .buttonStyle(.bordered)
                }
            }
        } header: {
            Text("Вёрстка по замеру")
        } footer: {
            Text("Короткие отрывки в разных кеглях, интерлиньяжах, полях и гарнитурах, замер темпа и пара вопросов. Подсказка по обычному чтению считает только темп сессий при разных настройках; данные остаются на устройстве.")
        }
        .task(id: calibration.passive) { await refreshHint() }
        .sheet(item: $running) { context in
            CalibrationView(context: context, settings: settings) { set in
                settings = settings.applying(set)
            }
            #if os(macOS)
            .frame(minWidth: 680, minHeight: 620)
            #endif
        }
    }

    private func refreshHint() async {
        guard calibration.passive else { return }
        let sessions = await LibraryStore().readingSessions()
        hint = PassiveTuning.hint(sessions: sessions, timeline: calibration.timeline, current: TypographySet(settings))
    }
}

/// История калибровок: когда, на чём, что получилось; набор можно применить снова.
struct CalibrationHistoryView: View {
    @Binding var settings: ReaderSettings
    @State private var calibration = TypographyCalibration.shared

    var body: some View {
        Form {
            ForEach(calibration.history) { result in
                Section {
                    Label(result.context.title, systemImage: result.context.symbol).font(.headline)
                    Text(result.report.headline)
                    ForEach(result.report.details, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                    LabeledContent("Набор", value: result.report.result.summary)
                    HStack {
                        if result.context != .night {
                            Button("Применить снова") {
                                settings = settings.applying(result.report.result)
                                calibration.adopt(result.report.result, for: result.context, result: result.id)
                            }
                        }
                        Spacer()
                        Button("Удалить", role: .destructive) { calibration.deleteHistory(result.id) }
                    }
                    .buttonStyle(.bordered)
                } header: {
                    Text("\(result.date.formatted(date: .abbreviated, time: .shortened)) · \(result.sourceTitle)")
                } footer: {
                    if result.applied { Text("Применён") }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("История калибровок")
    }
}
