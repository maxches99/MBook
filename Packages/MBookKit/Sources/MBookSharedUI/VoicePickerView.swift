import MBookSpeech
import SwiftUI

/// Голос для чтения вслух — на язык книги: «Автоматически», «Мой голос» (личный
/// голос читателя) и голоса системы. Выбор запоминается для языка, не для книги.
public struct VoicePickerView: View {
    let language: String?
    let onChange: () -> Void

    @State private var selected: String?
    @State private var voices: [SpeechVoices.Option] = []
    /// Личные голоса всех языков: подсказать, что голос есть, но на другом языке.
    @State private var personalElsewhere: [SpeechVoices.Option] = []
    @State private var access = SpeechVoices.personalVoiceAccess
    @State private var isRequesting = false
    @State private var preview = VoicePreview()
    @Environment(\.dismiss) private var dismiss

    public init(language: String?, onChange: @escaping () -> Void) {
        self.language = language
        self.onChange = onChange
    }

    private var key: String { SpeechVoices.languageKey(language) }

    private var languageName: String {
        Locale.current.localizedString(forLanguageCode: key)?.capitalized(with: .current) ?? key
    }

    private var personal: [SpeechVoices.Option] { voices.filter(\.isPersonal) }

    private var system: [SpeechVoices.Option] {
        voices.filter { !$0.isPersonal && !$0.isNovelty }
            .sorted { $0.quality != $1.quality ? $0.quality > $1.quality : $0.name < $1.name }
    }

    private var automatic: SpeechVoices.Option? {
        SpeechVoices.pick(preferred: nil, from: voices, language: language)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    row(title: String(localized: "Автоматически"), subtitle: automatic?.name, id: nil)
                } footer: {
                    Text("Лучший установленный голос для языка книги: \(languageName).")
                }

                Section {
                    personalSection
                } header: {
                    Text("Мой голос")
                } footer: {
                    Text("Личный голос — ваш собственный голос, созданный в настройках системы. Им можно читать книги на том языке, на котором он записан.")
                }

                Section {
                    if system.isEmpty {
                        Text("Для этого языка голосов не установлено.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(system) { voice in
                        row(title: voice.name, subtitle: qualityLabel(voice.quality), id: voice.id, option: voice)
                    }
                } header: {
                    Text("Голоса: \(languageName)")
                } footer: {
                    Text(Self.downloadHint)
                }
            }
            .navigationTitle("Голос")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 440)
        #endif
        .onAppear(perform: reload)
        .onDisappear { preview.stop() }
    }

    // MARK: - Мой голос

    @ViewBuilder
    private var personalSection: some View {
        switch access {
        case .unsupported:
            Text("На этом устройстве личный голос недоступен.")
                .foregroundStyle(.secondary)
        case .notDetermined:
            Button {
                isRequesting = true
                Task {
                    access = await SpeechVoices.requestPersonalVoiceAccess()
                    isRequesting = false
                    reload()
                }
            } label: {
                Label("Разрешить читать моим голосом", systemImage: "person.wave.2")
            }
            .disabled(isRequesting)
        case .denied:
            Text(Self.deniedHint)
                .foregroundStyle(.secondary)
        case .authorized:
            if personal.isEmpty {
                if let other = personalElsewhere.first {
                    let name = Locale.current.localizedString(forLanguageCode: SpeechVoices.languageKey(other.language)) ?? other.language
                    Text("Ваш голос записан на языке «\(name)» — им читаются только книги на этом языке.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(Self.createHint)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(personal) { voice in
                row(title: voice.name, subtitle: String(localized: "Личный голос"), id: voice.id, option: voice)
            }
        }
    }

    // MARK: - Строки

    private func row(title: String, subtitle: String?, id: String?, option: SpeechVoices.Option? = nil) -> some View {
        Button {
            selected = id
            SpeechVoices.setPreferred(id, for: language)
            onChange()
            if let sample = option ?? automatic { preview.play(sample) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if selected == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }

    private func qualityLabel(_ quality: SpeechVoices.Quality) -> String? {
        switch quality {
        case .premium: String(localized: "Премиум")
        case .enhanced: String(localized: "Улучшенный")
        case .standard: nil
        }
    }

    private func reload() {
        access = SpeechVoices.personalVoiceAccess
        let all = SpeechVoices.installed()
        voices = all.filter { SpeechVoices.languageKey($0.language) == key }
        personalElsewhere = all.filter { $0.isPersonal && SpeechVoices.languageKey($0.language) != key }
        // Выбранный голос пропал (удалили, отозвали доступ к личному) — значит, «Автоматически».
        let preferred = SpeechVoices.preferredIdentifier(for: language)
        selected = voices.contains { $0.id == preferred } ? preferred : nil
    }

    // MARK: - Подсказки

    #if os(macOS)
    static let settingsPath = String(localized: "Системные настройки → Универсальный доступ → Личный голос")
    static let downloadHint = String(localized: "Улучшенные и премиум-голоса скачиваются в Системных настройках: Универсальный доступ → Устное содержимое → Системный голос → Управлять голосами.")
    #else
    static let settingsPath = String(localized: "Настройки → Универсальный доступ → Личный голос")
    static let downloadHint = String(localized: "Улучшенные и премиум-голоса скачиваются в Настройках: Универсальный доступ → Устное содержимое → Голоса.")
    #endif

    static var createHint: String {
        String(localized: "Личного голоса пока нет. Создайте его: \(settingsPath) → «Создать личный голос». Нужно прочитать вслух несколько фраз, потом устройство само готовит голос. Когда он будет готов, он появится здесь.")
    }

    static var deniedHint: String {
        String(localized: "Доступ к личному голосу не разрешён. Включите его: \(settingsPath) — там же должно быть разрешено приложениям просить ваш голос.")
    }
}
