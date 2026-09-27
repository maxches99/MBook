import CoreText
import CryptoKit
import Foundation

/// Шрифты, встроенные в книги: зарегистрированы на процесс, пока открыта хотя бы
/// одна книга с ними. Ключ — хэш данных: две книги с одним и тем же файлом шрифта
/// делят регистрацию, а два разных подмножества одного «Minion Pro» из разных
/// книг не путаются — вёрстка создаёт шрифт из дескриптора по ключу, а не по
/// имени, которое у них одинаковое.
///
/// Парсер (EPUB) добавляет шрифты, вёрстка (FontProvider) только читает
/// дескрипторы — поэтому хранилище здесь, в общем для них модуле.
public final class EmbeddedFontStore: @unchecked Sendable {
    public static let shared = EmbeddedFontStore()

    /// Один замок на все обращения к демону шрифтов: одновременные первые запросы
    /// к нему из нескольких потоков зависают (ADR-024). Им же пользуется FontProvider.
    public static let coreTextLock = NSLock()

    private struct Entry {
        let descriptor: CTFontDescriptor
        var references: Int
    }

    private var entries: [String: Entry] = [:]
    private let lock = NSLock()

    public init() {}

    /// Регистрирует шрифт из данных и возвращает его ключ; nil — это не шрифт.
    /// Каждому `add` должен соответствовать `release`.
    public func add(_ data: Data) -> String? {
        let key = SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        if entries[key] != nil {
            entries[key]?.references += 1
            lock.unlock()
            return key
        }
        lock.unlock()

        Self.coreTextLock.lock()
        let descriptor = CTFontManagerCreateFontDescriptorFromData(data as CFData)
        if let descriptor {
            // На процесс: в систему не ставим (и на iOS не можем). Имя может совпасть
            // с уже зарегистрированным — не беда, шрифт всё равно создаётся из дескриптора.
            CTFontManagerRegisterFontDescriptors([descriptor] as CFArray, .process, true, nil)
        }
        Self.coreTextLock.unlock()
        guard let descriptor else { return nil }

        lock.lock()
        defer { lock.unlock() }
        if entries[key] != nil {
            // Пока регистрировали, тот же шрифт добавил другой поток: вторая
            // регистрация того же дескриптора ничего не меняет.
            entries[key]?.references += 1
        } else {
            entries[key] = Entry(descriptor: descriptor, references: 1)
        }
        return key
    }

    /// Книга закрыта: последняя ссылка снимает регистрацию. Созданные раньше CTFont
    /// остаются рабочими — они держат свои данные сами.
    public func release(_ key: String) {
        lock.lock()
        guard var entry = entries[key] else {
            lock.unlock()
            return
        }
        entry.references -= 1
        if entry.references > 0 {
            entries[key] = entry
            lock.unlock()
            return
        }
        entries[key] = nil
        lock.unlock()
        Self.coreTextLock.lock()
        CTFontManagerUnregisterFontDescriptors([entry.descriptor] as CFArray, .process, nil)
        Self.coreTextLock.unlock()
    }

    public func descriptor(for key: String) -> CTFontDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]?.descriptor
    }

    public func contains(_ key: String) -> Bool {
        descriptor(for: key) != nil
    }
}
