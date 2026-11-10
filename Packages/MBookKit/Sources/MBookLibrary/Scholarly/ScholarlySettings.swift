import Foundation

/// Настройки научного режима (ADR-118) — на устройстве, в `UserDefaults`: e-mail для Unpaywall
/// и подписи запросов, формат ссылки по умолчанию. E-mail в профиль и синхронизацию не идёт.
public struct ScholarlySettings: Sendable, Equatable {
    /// Адрес читателя. Пустой — его нет.
    public var email: String
    /// Искать открытую версию статьи по DOI через Unpaywall. По умолчанию выключено;
    /// без адреса не работает: Unpaywall требует e-mail в каждом запросе.
    public var usesUnpaywall: Bool
    /// Подписывать запросы к Crossref и arXiv этим адресом (User-Agent с `mailto:`) — так
    /// просят оба: с контактом запросы попадают в «вежливый» пул. По умолчанию выключено.
    public var signsRequests: Bool
    public var style: CitationStyle

    public init(email: String = "", usesUnpaywall: Bool = false, signsRequests: Bool = false, style: CitationStyle = .gost2008) {
        self.email = email
        self.usesUnpaywall = usesUnpaywall
        self.signsRequests = signsRequests
        self.style = style
    }

    enum Key {
        static let email = "scholarly.email"
        static let unpaywall = "scholarly.unpaywall"
        static let signs = "scholarly.signRequests"
        static let style = "scholarly.citationStyle"
    }

    public static func load(_ defaults: UserDefaults = .standard) -> ScholarlySettings {
        ScholarlySettings(
            email: defaults.string(forKey: Key.email) ?? "",
            usesUnpaywall: defaults.bool(forKey: Key.unpaywall),
            signsRequests: defaults.bool(forKey: Key.signs),
            style: defaults.string(forKey: Key.style).flatMap(CitationStyle.init(rawValue:)) ?? .gost2008
        )
    }

    public func save(_ defaults: UserDefaults = .standard) {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { defaults.removeObject(forKey: Key.email) } else { defaults.set(address, forKey: Key.email) }
        defaults.set(usesUnpaywall, forKey: Key.unpaywall)
        defaults.set(signsRequests, forKey: Key.signs)
        defaults.set(style.rawValue, forKey: Key.style)
    }

    /// Адрес, которым можно подписаться: похож на e-mail.
    public var validEmail: String? {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isPlausibleEmail(address) ? address : nil
    }

    /// Unpaywall зовём, только если его включили и дали адрес.
    public var unpaywallEmail: String? { usesUnpaywall ? validEmail : nil }

    /// Контакт для User-Agent — только если читатель разрешил.
    public var contact: String? { signsRequests ? validEmail : nil }

    /// User-Agent запросов к Crossref, arXiv и Unpaywall: имя программы и, если читатель
    /// его дал, адрес для связи.
    public var userAgent: String {
        if let contact { return "MBook/1.0 (e-book reader; mailto:\(contact))" }
        return "MBook/1.0 (e-book reader)"
    }

    public static func isPlausibleEmail(_ text: String) -> Bool {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
              !text.contains(where: { $0.isWhitespace }) else { return false }
        return true
    }
}

/// Формат ссылки на источник: при копировании цитаты, в экспорте.
public enum CitationStyle: String, CaseIterable, Sendable, Identifiable, Codable {
    /// ГОСТ Р 7.0.5–2008: библиографическая ссылка (затекстовая или подстрочная).
    case gost2008
    /// ГОСТ Р 7.0.100–2018: библиографическое описание, как в списке литературы.
    case gost2018
    case apa7
    case bibtex

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gost2008: String(localized: "ГОСТ Р 7.0.5–2008")
        case .gost2018: String(localized: "ГОСТ Р 7.0.100–2018")
        case .apa7: String(localized: "APA 7")
        case .bibtex: String(localized: "BibTeX")
        }
    }
}
