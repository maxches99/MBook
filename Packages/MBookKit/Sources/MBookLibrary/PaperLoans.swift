import Foundation

/// Кому дал почитать (ADR-119): выдать, вернуть, список выданных, напоминания.
public enum PaperLoans {
    /// Выданная книга — для списка «У кого мои книги».
    public struct Lent: Hashable, Identifiable, Sendable {
        public let book: PaperBook
        public let loan: PaperLoan
        public var id: UUID { loan.id }

        public init(book: PaperBook, loan: PaperLoan) {
            self.book = book
            self.loan = loan
        }
    }

    /// Напоминание «Лена держит „Лабиринт отражений“ уже месяц».
    public struct Reminder: Hashable, Identifiable, Sendable {
        /// Id запроса уведомления: дата в нём — сменили срок, значит, новый запрос.
        public let id: String
        public let bookID: UUID
        public let loanID: UUID
        public let title: String
        public let borrower: String
        public let lentAt: Date
        public let date: Date
    }

    public static let reminderPrefix = "paper-loan-"
    /// Напоминать утром, а не в час, когда книгу отдали.
    public static let reminderHour = 10
    public static let weekChoices = [1, 2, 3, 4, 6, 8, 12]

    /// Выдать книгу: открытая выдача может быть одна — прежняя, если её забыли закрыть,
    /// считается возвращённой сейчас.
    public static func lend(_ book: PaperBook, to borrower: String, at date: Date = Date(), remindAfterWeeks: Int?, note: String? = nil) -> PaperBook {
        var book = book
        var loans = book.loans ?? []
        for index in loans.indices where loans[index].isOpen {
            loans[index].returnedAt = date
            loans[index].updatedAt = date
        }
        let name = borrower.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        var loan = PaperLoan(borrower: name, lentAt: date, remindAfterWeeks: remindAfterWeeks,
                             note: note.flatMap { $0.isEmpty ? nil : $0 })
        loan.updatedAt = date
        loans.append(loan)
        book.loans = loans
        book.updatedAt = date
        return book
    }

    /// Вернули.
    public static func markReturned(_ book: PaperBook, at date: Date = Date()) -> PaperBook {
        var book = book
        guard var loans = book.loans else { return book }
        for index in loans.indices where loans[index].isOpen {
            loans[index].returnedAt = date
            loans[index].updatedAt = date
        }
        book.loans = loans
        book.updatedAt = date
        return book
    }

    /// Книги на руках — давно отданные сверху.
    public static func lent(_ books: [PaperBook]) -> [Lent] {
        books.compactMap { book in book.openLoan.map { Lent(book: book, loan: $0) } }
            .sorted { ($0.loan.lentAt, $0.loan.id.uuidString) < ($1.loan.lentAt, $1.loan.id.uuidString) }
    }

    /// Когда напомнить: через N недель после выдачи, в десять утра.
    public static func reminderDate(_ loan: PaperLoan, calendar: Calendar = .current) -> Date? {
        guard loan.isOpen, let weeks = loan.remindAfterWeeks, weeks > 0,
              let day = calendar.date(byAdding: .day, value: weeks * 7, to: calendar.startOfDay(for: loan.lentAt)) else { return nil }
        return calendar.date(bySettingHour: reminderHour, minute: 0, second: 0, of: day)
    }

    /// Срок вышел, а книга всё ещё не вернулась.
    public static func isOverdue(_ loan: PaperLoan, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        reminderDate(loan, calendar: calendar).map { $0 <= now } ?? false
    }

    /// Какие напоминания должны стоять: по открытым выдачам со сроком в будущем.
    /// Прошедший срок не переставляется — напоминание уже пришло, а книга в списке
    /// выданных отмечена просроченной.
    public static func reminders(_ books: [PaperBook], now: Date = Date(), calendar: Calendar = .current) -> [Reminder] {
        let format = DateFormatter()
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd"
        return lent(books).compactMap { item in
            guard let date = reminderDate(item.loan, calendar: calendar), date > now else { return nil }
            return Reminder(
                id: "\(reminderPrefix)\(item.loan.id.uuidString)-\(format.string(from: date))",
                bookID: item.book.id, loanID: item.loan.id, title: item.book.title,
                borrower: item.loan.borrower, lentAt: item.loan.lentAt, date: date
            )
        }
    }

    /// Что снять и что поставить: стоящие запросы с нашим префиксом против нужных.
    public static func diff(pending: [String], wanted: [Reminder]) -> (remove: [String], add: [Reminder]) {
        let ours = Set(pending.filter { $0.hasPrefix(reminderPrefix) })
        let wantedIDs = Set(wanted.map(\.id))
        return (ours.subtracting(wantedIDs).sorted(), wanted.filter { !ours.contains($0.id) })
    }
}
