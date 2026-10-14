import MBookReader
import MBookSpeech
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Переключатель «Радиоспектакль» в настройках (ADR-104).
public struct RolePlaySettingsSection: View {
    @AppStorage(RolePlaySettings.enabledKey) private var enabled = false

    public init() {}

    public var body: some View {
        Section {
            Toggle("Чтение по ролям", isOn: $enabled)
        } header: {
            Text("Радиоспектакль")
        } footer: {
            Text("«Читать вслух» получает режим «По ролям»: реплики персонажей звучат разными голосами системы, слова автора — голосом рассказчика. Кто говорит, определяется по ремаркам и чередованию реплик, неясное — моделью на устройстве.")
        }
    }
}

/// Персонажи и голоса «радиоспектакля», голос рассказчика и экспорт в M4B.
public struct RolePlaySheet: View {
    let roles: RolePlayController
    let export: RoleExportController
    let onClose: () -> Void

    @State private var preview = VoicePreview()
    @State private var scope = RoleExportController.Scope.chapter
    @State private var confirmsReset = false
    #if canImport(UIKit) && !os(watchOS)
    @State private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    public init(roles: RolePlayController, export: RoleExportController, onClose: @escaping () -> Void) {
        self.roles = roles
        self.export = export
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            Form {
                narratorSection
                charactersSection
                modelSection
                exportSection
                Section {
                    Button("Раздать голоса заново", role: .destructive) { confirmsReset = true }
                } footer: {
                    Text("Забыть ручные правки, объединения и ответы модели для этой книги.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Голоса персонажей")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово", action: onClose)
                }
            }
            .confirmationDialog("Раздать голоса заново?", isPresented: $confirmsReset) {
                Button("Раздать заново", role: .destructive) { Task { await roles.reset() } }
            }
            .task { await roles.prepare() }
            .onDisappear { preview.stop() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    // MARK: - Рассказчик

    private var narratorSection: some View {
        Section {
            Picker("Рассказчик", selection: Binding(
                get: { roles.cast.narratorVoiceID ?? "" },
                set: { roles.setNarratorVoice($0.isEmpty ? nil : $0) }
            )) {
                Text("Как у чтения вслух").tag("")
                ForEach(roles.voices) { voice in
                    Text(voiceTitle(voice)).tag(voice.id)
                }
            }
        } footer: {
            Text("«Как у чтения вслух» — голос, выбранный для языка книги, в том числе «Мой голос».")
        }
    }

    // MARK: - Персонажи

    private var charactersSection: some View {
        Section {
            if roles.members.isEmpty {
                Text("Персонажи появятся, когда начнётся чтение по ролям.")
                    .foregroundStyle(.secondary)
            }
            ForEach(roles.members) { member in
                memberRow(member)
            }
        } header: {
            Text("Персонажи")
        } footer: {
            if roles.coverage.total > 0 {
                Text("Говорящий известен у \(roles.coverage.known) из \(roles.coverage.total) реплик. Остальные звучат голосом «Неизвестный» нужного пола.")
            }
        }
    }

    private func memberRow(_ member: CastMember) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(member))
                HStack(spacing: 6) {
                    Text(genderTitle(member.gender))
                    if let voice = roles.voiceName(member.voiceID) {
                        Text("·")
                        Text(voice)
                    }
                    if member.pitch != 1 || member.rate != 1 {
                        Text("·")
                        Text("тон изменён")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                let merged = roles.merged(into: member.id)
                if !merged.isEmpty {
                    Text("Вместе с: \(merged.map(displayName).joined(separator: ", "))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                play(member)
            } label: {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Прослушать")
            Menu {
                voiceMenu(member)
                genderMenu(member)
                mergeMenu(member)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Изменить")
        }
    }

    @ViewBuilder
    private func voiceMenu(_ member: CastMember) -> some View {
        Menu("Голос") {
            Button("Автоматически") { roles.setVoice(nil, for: member.id) }
            ForEach(VoiceGender.allCases, id: \.self) { gender in
                let matching = roles.voices.filter { $0.gender == gender && !$0.isPersonal }
                if !matching.isEmpty {
                    Section(genderTitle(gender)) {
                        ForEach(matching) { voice in
                            Button(voiceTitle(voice)) { roles.setVoice(voice.id, for: member.id) }
                        }
                    }
                }
            }
            let other = roles.voices.filter { $0.gender == nil || $0.isPersonal }
            if !other.isEmpty {
                Section("Другие") {
                    ForEach(other) { voice in
                        Button(voiceTitle(voice)) { roles.setVoice(voice.id, for: member.id) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func genderMenu(_ member: CastMember) -> some View {
        if !member.isUnknown {
            Menu("Пол") {
                Button("Мужской") { roles.setGender(.male, for: member.id) }
                Button("Женский") { roles.setGender(.female, for: member.id) }
                Button("Не знаю") { roles.setGender(nil, for: member.id) }
            }
        }
    }

    @ViewBuilder
    private func mergeMenu(_ member: CastMember) -> some View {
        let others = roles.members.filter { $0.id != member.id && !$0.isUnknown }
        if !member.isUnknown, !others.isEmpty {
            Menu("Объединить с…") {
                ForEach(others) { other in
                    Button(displayName(other)) { roles.merge(member.id, into: other.id) }
                }
            }
        }
        let merged = roles.merged(into: member.id)
        if !merged.isEmpty {
            Menu("Разъединить") {
                ForEach(merged) { other in
                    Button(displayName(other)) { roles.unmerge(other.id) }
                }
            }
        }
    }

    // MARK: - Модель

    @ViewBuilder
    private var modelSection: some View {
        switch roles.modelState {
        case .unavailable(let reason):
            Section {
                Text(reason).foregroundStyle(.secondary)
            } header: {
                Text("Модель на устройстве")
            } footer: {
                Text("Без модели работают ремарки («сказал Пьер») и чередование реплик.")
            }
        case .working(let done, let total):
            Section("Модель на устройстве") {
                if total > 0 {
                    ProgressView(value: Double(done), total: Double(total)) {
                        Text("Уточняет, кто говорит в этой главе")
                    }
                } else {
                    ProgressView { Text("Уточняет, кто говорит в этой главе") }
                }
            }
        case .idle, .done:
            EmptyView()
        }
    }

    // MARK: - Экспорт

    private var exportSection: some View {
        Section {
            switch export.phase {
            case .idle, .failed:
                Picker("Что озвучить", selection: $scope) {
                    ForEach(RoleExportController.Scope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                Button {
                    beginBackgroundTime()
                    export.start(scope)
                } label: {
                    Label("Сохранить аудиокнигу M4B", systemImage: "waveform")
                }
                if case .failed(let message) = export.phase {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            case .working(let fraction, let chapter):
                ProgressView(value: fraction) {
                    Text(chapter.isEmpty ? String(localized: "Готовим текст…") : chapter)
                        .lineLimit(1)
                } currentValueLabel: {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                }
                Button("Отменить", role: .cancel) { export.cancel() }
            case .finishing:
                ProgressView { Text("Собираем M4B с главами…") }
            case .done(let url):
                ShareLink(item: url) {
                    Label("Поделиться файлом", systemImage: "square.and.arrow.up")
                }
                Button {
                    Task { await export.addToShelf() }
                } label: {
                    Label(export.addedToShelf ? String(localized: "На полке") : String(localized: "Добавить на полку"),
                          systemImage: export.addedToShelf ? "checkmark" : "books.vertical")
                }
                .disabled(export.addedToShelf)
                Button("Озвучить ещё") { export.reset() }
            }
        } header: {
            Text("Аудиокнига")
        } footer: {
            Text("Озвучка по ролям в файл M4B с главами — быстрее, чем вслух, но долгая книга займёт время. Приложение должно оставаться открытым.")
        }
        .onChange(of: export.isWorking) { _, working in
            if !working { endBackgroundTime() }
        }
    }

    // MARK: - Вспомогательное

    private func play(_ member: CastMember) {
        guard let id = member.voiceID, let voice = roles.voices.first(where: { $0.id == id }) else { return }
        preview.play(SpeechVoices.Option(id: voice.id, name: voice.name, language: voice.language, quality: voice.quality))
    }

    private func displayName(_ member: CastMember) -> String {
        switch member.id {
        case RoleCast.unknownMale: String(localized: "Неизвестный")
        case RoleCast.unknownFemale: String(localized: "Неизвестная")
        case RoleCast.unknown: String(localized: "Неизвестно кто")
        default: member.name
        }
    }

    private func genderTitle(_ gender: VoiceGender?) -> String {
        switch gender {
        case .male: String(localized: "Мужской")
        case .female: String(localized: "Женский")
        case nil: String(localized: "Пол неизвестен")
        }
    }

    private func voiceTitle(_ voice: RoleVoice) -> String {
        switch voice.quality {
        case .premium: voice.name + " · " + String(localized: "премиум")
        case .enhanced: voice.name + " · " + String(localized: "улучшенный")
        case .standard: voice.name
        }
    }

    /// На iPhone экспорт идёт, пока приложение открыто; немного времени после ухода — у системы.
    private func beginBackgroundTime() {
        #if canImport(UIKit) && !os(watchOS)
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "RolePlayExport") {
            endBackgroundTime()
        }
        #endif
    }

    private func endBackgroundTime() {
        #if canImport(UIKit) && !os(watchOS)
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
        #endif
    }
}
