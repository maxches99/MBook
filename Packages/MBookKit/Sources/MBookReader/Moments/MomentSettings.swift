import Foundation

/// Что делать после отметки момента (ADR-117).
public enum MomentAfterMark: String, CaseIterable, Sendable {
    /// Только закладка.
    case bookmark
    /// Закладка и диктовка заметки: не заговорили — остаётся просто закладка.
    case dictate
}

/// Звук книги, пока диктуют.
public enum MomentBookAudio: String, CaseIterable, Sendable {
    case pause
    /// Тише, но не останавливать. У чтения вслух громкость фразы своя, — там пауза.
    case duck
}

/// На каком языке распознавать заметку.
public enum MomentNoteLanguage: String, CaseIterable, Sendable {
    /// Язык системы: о книге на английском говорят обычно на своём.
    case system
    case book
}

/// Откуда отметили — для подписей и сигналов.
public enum MomentSource: String, Sendable {
    /// Кнопка закладки системного пульта: экран блокировки, Пункт управления, машина.
    case remote
    case watch
    /// Команда «Отметить момент»: Siri, кнопка действия, «Команды».
    case intent
    /// Кнопка в плеере или в плашке чтения вслух.
    case button
    /// Сочетание клавиш и меню на Mac (и iPad с клавиатурой).
    case keyboard
}

/// Настройки «Отметить момент» — на устройстве (едут в резервной копии, как прочие).
public enum MomentSettings {
    private static var defaults: UserDefaults { .standard }

    public static var after: MomentAfterMark {
        get { defaults.string(forKey: "moment.after").flatMap(MomentAfterMark.init) ?? .dictate }
        set { defaults.set(newValue.rawValue, forKey: "moment.after") }
    }

    public static var bookAudio: MomentBookAudio {
        get { defaults.string(forKey: "moment.audio").flatMap(MomentBookAudio.init) ?? .pause }
        set { defaults.set(newValue.rawValue, forKey: "moment.audio") }
    }

    /// Хранить запись голоса рядом с заметками книги. По умолчанию — нет: только текст.
    public static var keepsRecording: Bool {
        get { defaults.bool(forKey: "moment.keepRecording") }
        set { defaults.set(newValue, forKey: "moment.keepRecording") }
    }

    public static var language: MomentNoteLanguage {
        get { defaults.string(forKey: "moment.language").flatMap(MomentNoteLanguage.init) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: "moment.language") }
    }

    /// Язык распознавания: системы или книги.
    public static func recognitionLanguage(book: String?) -> String? {
        switch language {
        case .system: Locale.preferredLanguages.first ?? Locale.current.identifier
        case .book: book ?? Locale.preferredLanguages.first
        }
    }
}
