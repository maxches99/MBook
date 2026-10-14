import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Один запрос к языковой модели: инструкции, материал и потолок длины ответа.
/// Запрос всегда самостоятельный — новая сессия без истории: окно модели
/// маленькое (~4 тыс. токенов), и всё нужное каждый раз кладём в промпт сами.
public struct RecapRequest: Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// Конспект куска главы.
        case chunk
        /// Сведение нескольких конспектов в один.
        case merge
        /// Итоговый пересказ «Что было раньше».
        case recap
        /// Пересказ одной главы.
        case chapter
        /// Ответ на вопрос.
        case answer
        /// Связи персонажей и события куска главы.
        case relations
        /// Глоссы подстрочника для предложения, где выравнивание ненадёжно (ADR-107).
        case gloss
        /// Разбор предложения: формы слов, грамматика, выражения (ADR-107).
        case analysis
        /// Абзац проще, на уровне читателя (ADR-107).
        case simplify
        /// Маршруты чтения (ADR-108): чья глава, когда она происходит.
        case route
        /// Кто говорит реплики куска главы (ADR-104).
        case roles
    }

    public let kind: Kind
    public let instructions: String
    public let prompt: String
    public let maxTokens: Int

    public init(kind: Kind, instructions: String, prompt: String, maxTokens: Int) {
        self.kind = kind
        self.instructions = instructions
        self.prompt = prompt
        self.maxTokens = maxTokens
    }
}

/// Абстракция над моделью: в приложении — Apple Foundation Models на устройстве,
/// в тестах — подделка, которая записывает промпты.
public protocol RecapLanguageModel: Sendable {
    /// Ответ потоком: каждый элемент — весь текст ответа на этот момент.
    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error>
}

extension RecapLanguageModel {
    /// Ответ целиком.
    public func respond(_ request: RecapRequest) async throws -> String {
        var last = ""
        for try await partial in stream(request) { last = partial }
        return last
    }
}

/// Ошибки модели, сведённые к тому, что с ними делать.
public enum RecapModelError: Error, Equatable, Sendable {
    /// Запрос не влез в окно модели — материал надо ужать.
    case contextOverflow
    /// Модель не работает с языком текста.
    case unsupportedLanguage
    /// Отказ или защитный фильтр: кусок пропускаем, а не падаем.
    case refused
    /// Модель пропала (выключили Apple Intelligence, удалили ресурсы).
    case unavailable
    case other(String)
}

// MARK: - Доступность

/// Почему пересказ недоступен. Первые два случая — пункт меню не показываем
/// вовсе: на этом устройстве ничего не изменится. Остальные — показываем
/// с понятной причиной: их можно исправить.
public enum RecapAvailability: Sendable, Equatable {
    case available
    /// Система старше iOS 26 / macOS 26 или сборка без FoundationModels.
    case unsupportedSystem
    /// Устройство не поддерживает Apple Intelligence.
    case deviceNotEligible
    /// Apple Intelligence выключен в настройках.
    case appleIntelligenceNotEnabled
    /// Модель ещё загружается.
    case modelNotReady
    /// Модель не понимает язык книги (код языка).
    case unsupportedLanguage(String)

    /// Прятать ли пункт совсем.
    public var isHidden: Bool {
        self == .unsupportedSystem || self == .deviceNotEligible
    }

    public var isAvailable: Bool { self == .available }

    /// Что сказать читателю.
    public var message: String {
        switch self {
        case .available:
            String(localized: "Модель на устройстве готова.")
        case .unsupportedSystem:
            String(localized: "Нужна iOS 26 или macOS 26 с Apple Intelligence.")
        case .deviceNotEligible:
            String(localized: "Это устройство не поддерживает Apple Intelligence.")
        case .appleIntelligenceNotEnabled:
            String(localized: "Включите Apple Intelligence в Настройках — пересказ делает модель на устройстве.")
        case .modelNotReady:
            String(localized: "Модель Apple Intelligence ещё загружается. Попробуйте чуть позже.")
        case .unsupportedLanguage(let code):
            String(localized: "Модель на устройстве пока не понимает язык книги: \(RecapLanguages.displayName(code)).")
        }
    }
}

/// Системная модель: что с ней и какие языки она знает.
public enum RecapModels {
    /// Состояние модели без учёта языка книги.
    public static var systemAvailability: RecapAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return .available
            case .unavailable(.deviceNotEligible): return .deviceNotEligible
            case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceNotEnabled
            case .unavailable(.modelNotReady): return .modelNotReady
            case .unavailable: return .modelNotReady
            }
        }
        #endif
        return .unsupportedSystem
    }

    /// Коды языков (`en`, `de`, `zh`…), которые понимает модель.
    public static var supportedLanguages: Set<String> {
        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *) {
            return Set(SystemLanguageModel.default.supportedLanguages.compactMap { $0.languageCode?.identifier })
        }
        #endif
        return []
    }

    /// Модель на устройстве; nil — на этой системе её нет.
    public static func system() -> (any RecapLanguageModel)? {
        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *) { return SystemRecapModel() }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
/// Apple Foundation Models. Ограждения — «преобразование текста»: пересказываем
/// текст самой книги, а в романах бывают война и смерть, на которые обычный
/// фильтр отказывается отвечать.
@available(iOS 26, macOS 26, *)
struct SystemRecapModel: RecapLanguageModel {
    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
                    let session = LanguageModelSession(model: model, instructions: request.instructions)
                    // Температура пониже: пересказ, а не сочинение.
                    let options = GenerationOptions(temperature: 0.3, maximumResponseTokens: request.maxTokens)
                    for try await snapshot in session.streamResponse(to: request.prompt, options: options) {
                        continuation.yield(snapshot.content)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.map(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func map(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        guard let error = error as? LanguageModelSession.GenerationError else {
            return RecapModelError.other(error.localizedDescription)
        }
        switch error {
        case .exceededContextWindowSize: return RecapModelError.contextOverflow
        case .unsupportedLanguageOrLocale: return RecapModelError.unsupportedLanguage
        case .guardrailViolation, .refusal: return RecapModelError.refused
        case .assetsUnavailable: return RecapModelError.unavailable
        default: return RecapModelError.other(error.localizedDescription)
        }
    }
}
#endif

// MARK: - Языки

/// На каком языке отвечать. Конспекты глав пишутся на языке книги — так точнее
/// и кэш не зависит от интерфейса; итог — на языке интерфейса, если модель его
/// знает, иначе на языке книги.
public enum RecapLanguages {
    public enum Resolution: Sendable, Equatable {
        case answer(in: String)
        case unsupportedBook(String)
    }

    /// `book` — код языка книги (nil — неизвестен), `interface` — предпочтительные
    /// языки интерфейса по порядку, `supported` — что знает модель.
    public static func resolve(book: String?, interface: [String], supported: Set<String>) -> Resolution {
        let bookCode = book.map(code)
        if let bookCode, !supported.contains(bookCode) { return .unsupportedBook(bookCode) }
        if let ui = interface.map(code).first(where: supported.contains) { return .answer(in: ui) }
        if let bookCode { return .answer(in: bookCode) }
        return .answer(in: supported.contains("en") ? "en" : (supported.sorted().first ?? "en"))
    }

    /// «ru-RU», «en_GB», «RUS» → «ru», «en»; трёхбуквенные коды FB2 тоже бывают.
    public static func code(_ identifier: String) -> String {
        let base = identifier.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? identifier
        let threeLetter = ["rus": "ru", "eng": "en", "deu": "de", "ger": "de", "fra": "fr", "fre": "fr", "spa": "es",
                           "ita": "it", "jpn": "ja", "zho": "zh", "chi": "zh", "ukr": "uk", "por": "pt"]
        return threeLetter[base] ?? base
    }

    /// Название языка для читателя — на языке интерфейса.
    public static func displayName(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    /// Название языка для инструкций модели — по-английски.
    static func englishName(_ code: String) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    /// Языки с плотной записью (иероглифы): токен — почти знак, а не пол-слова.
    static func isDense(_ code: String) -> Bool {
        ["zh", "ja", "ko"].contains(code)
    }
}
