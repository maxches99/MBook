import MBookLibrary
import SwiftUI
import UserNotifications
#if os(iOS)
import ContactsUI
#endif

/// Напоминания «вернули ли книгу» (ADR-119): ставятся по открытым выдачам через N недель
/// утром. Выдачи синхронизируются, поэтому напоминание ставит каждое устройство.
@MainActor
public enum PaperLoanReminders {
    public static func refresh(_ store: LibraryStore, now: Date = Date()) async {
        guard ReturnReminder.isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        let wanted = PaperLoans.reminders(await store.paperBooks(), now: now)
        let diff = PaperLoans.diff(pending: pending, wanted: wanted)
        if !diff.remove.isEmpty { center.removePendingNotificationRequests(withIdentifiers: diff.remove) }
        for reminder in diff.add {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Вернули «\(reminder.title)»?")
            let lent = reminder.lentAt.formatted(date: .long, time: .omitted)
            content.body = String(localized: "Дали почитать: \(reminder.borrower), \(lent). Если книга уже дома — отметьте в MBook.")
            content.sound = .default
            content.userInfo = ["paperBook": reminder.bookID.uuidString]
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: reminder.date)
            let request = UNNotificationRequest(identifier: reminder.id, content: content,
                                                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
            try? await center.add(request)
        }
    }
}

/// «Дать почитать»: кому (своими словами или из контактов — берётся только имя), когда,
/// напомнить ли.
struct PaperLendSheet: View {
    let book: PaperBook
    let onLend: (_ borrower: String, _ date: Date, _ weeks: Int?) -> Void
    @State private var borrower = ""
    @State private var date = Date()
    @State private var remind = true
    @State private var weeks = 4
    @State private var showsContacts = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Кому", text: $borrower)
                    #if os(iOS)
                    Button { showsContacts = true } label: { Label("Выбрать из контактов", systemImage: "person.crop.circle") }
                    #endif
                    DatePicker("Когда", selection: $date, in: ...Date(), displayedComponents: .date)
                } footer: {
                    #if os(iOS)
                    Text("Из контакта берётся только имя: адресная книга никуда не загружается, доступ к ней не нужен.")
                    #endif
                }
                Section {
                    Toggle("Напомнить", isOn: $remind)
                    if remind {
                        Picker("Через", selection: $weeks) {
                            ForEach(PaperLoans.weekChoices, id: \.self) { count in
                                Text(Self.weeksTitle(count)).tag(count)
                            }
                        }
                    }
                } footer: {
                    Text("Уведомление придёт утром — спросить, вернули ли книгу.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Дать почитать")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        onLend(borrower, date, remind ? weeks : nil)
                        dismiss()
                    }
                    .disabled(borrower.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            #if os(iOS)
            .sheet(isPresented: $showsContacts) {
                ContactNamePicker { name in
                    showsContacts = false
                    if let name { borrower = name }
                }
                .ignoresSafeArea()
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 320)
        #endif
    }

    static func weeksTitle(_ count: Int) -> String {
        count == 1 ? String(localized: "неделю") : String(localized: "\(count) нед.")
    }
}

#if os(iOS)
/// Системный выбор контакта: работает без разрешения на контакты — приложение получает
/// только выбранную карточку, и из неё берётся имя.
struct ContactNamePicker: UIViewControllerRepresentable {
    let onPick: (String?) -> Void

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        picker.displayedPropertyKeys = []
        return picker
    }

    func updateUIViewController(_ controller: CNContactPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, CNContactPickerDelegate {
        let onPick: (String?) -> Void
        init(onPick: @escaping (String?) -> Void) { self.onPick = onPick }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let name = CNContactFormatter.string(from: contact, style: .fullName)
                ?? [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            onPick(name.isEmpty ? nil : name)
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { onPick(nil) }
    }
}
#endif

/// «У кого мои книги»: открытые выдачи, давно отданные сверху; просроченные — оранжевым.
struct PaperLentListView: View {
    let model: PaperShelfModel
    var onOpenBook: ((String) -> Void)?

    var body: some View {
        let lent = PaperLoans.lent(model.books)
        Group {
            if lent.isEmpty {
                ContentUnavailableView("Все книги дома", systemImage: "house",
                                       description: Text("Отметьте в карточке бумажной книги, кому дали почитать, — она появится здесь."))
            } else {
                List {
                    ForEach(lent) { item in
                        NavigationLink {
                            PaperBookDetailView(model: model, bookID: item.book.id, onOpenBook: onOpenBook)
                        } label: {
                            PaperLoanRow(item: item)
                        }
                        .swipeActions {
                            Button("Вернули", systemImage: "arrow.uturn.backward") {
                                Task { await model.markReturned(item.book.id) }
                            }
                            .tint(.green)
                        }
                    }
                }
            }
        }
        .navigationTitle("Выданные книги")
    }
}

struct PaperLoanRow: View {
    let item: PaperLoans.Lent

    var body: some View {
        let overdue = PaperLoans.isOverdue(item.loan)
        VStack(alignment: .leading, spacing: 3) {
            Text(item.book.title).font(.body.weight(.medium)).lineLimit(2)
            Label {
                Text("\(item.loan.borrower) · с \(item.loan.lentAt.formatted(date: .abbreviated, time: .omitted))")
            } icon: {
                Image(systemName: overdue ? "exclamationmark.circle" : "person")
            }
            .font(.caption)
            .foregroundStyle(overdue ? .orange : .secondary)
        }
    }
}
