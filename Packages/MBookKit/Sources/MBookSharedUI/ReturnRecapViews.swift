import Foundation
import MBookLibrary
import MBookReader
import SwiftUI
import UserNotifications

/// Карточка поверх страницы после перерыва (ADR-089): сколько дней не читали,
/// короткий пересказ, на чём остановились, кто встречался недавно, ваши цитаты
/// рядом. Всё — только из прочитанного.
public struct ReturnRecapCardView: View {
    let card: ReturnRecapCard
    /// «Подробнее» — полный «Что было раньше»; nil — модели на устройстве нет.
    let onMore: (() -> Void)?
    let onContinue: () -> Void
    @State private var expanded: String?

    public init(card: ReturnRecapCard, onMore: (() -> Void)?, onContinue: @escaping () -> Void) {
        self.card = card
        self.onMore = onMore
        self.onContinue = onContinue
    }

    public var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture(perform: onContinue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding([.horizontal, .top], 20)
                    .padding(.bottom, 12)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        summary
                        lastRead
                        people
                        notes
                    }
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                buttons
                    .padding(20)
            }
            .frame(maxWidth: 520)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 6)
            .padding(.horizontal, 16)
            .padding(.vertical, 48)
            .accessibilityAddTraits(.isModal)
        }
        .transition(.opacity)
        #if os(macOS)
        .onExitCommand(perform: onContinue)
        #endif
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Вы не открывали книгу \(card.days) дней")
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if !card.chapterTitle.isEmpty {
                    Text(card.chapterTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button(action: onContinue) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Закрыть")
        }
    }

    @ViewBuilder
    private var summary: some View {
        switch card.summary {
        case .none:
            EmptyView()
        case .preparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Готовлю короткий пересказ…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .ready(let text):
            section("Коротко о прочитанном") {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Пересказ — модель на устройстве, она иногда путает детали.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .unavailable(let reason):
            Label(reason, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var lastRead: some View {
        if !card.lastParagraphs.isEmpty {
            section("На чём остановились") {
                Text(card.lastParagraphs)
                    .font(.system(.callout, design: .serif))
                    .foregroundStyle(.primary.opacity(0.85))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var people: some View {
        if card.isLoadingPeople {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Ищу, кто встречался недавно…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if !card.people.isEmpty {
            section("Кто встречался недавно") {
                ForEach(card.people) { person in
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) {
                                expanded = expanded == person.id ? nil : person.id
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(person.name).font(.callout.weight(.medium))
                                Text("· \(person.recent) раз")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Image(systemName: expanded == person.id ? "chevron.up" : "chevron.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Кто это: \(person.name)")
                        .accessibilityHint("Где имя встретилось впервые")
                        if expanded == person.id {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Впервые — \(person.firstChapter)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !person.firstSnippet.isEmpty {
                                    Text(person.firstSnippet)
                                        .font(.caption)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.leading, 10)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var notes: some View {
        if !card.notes.isEmpty {
            section("Ваши цитаты рядом") {
                ForEach(card.notes) { note in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("«\(note.text)»")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        if let text = note.note {
                            Text(text)
                                .font(.caption)
                                .italic()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(note.chapter)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.yellow.opacity(0.7)).frame(width: 3)
                    }
                }
            }
        }
    }

    private var buttons: some View {
        HStack {
            if let onMore {
                Button("Подробнее", systemImage: "clock.arrow.circlepath", action: onMore)
                    .buttonStyle(.bordered)
            }
            Spacer()
            Button("Продолжить", action: onContinue)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}

/// Настройка: после скольких дней напоминать и уведомление.
public struct ReturnRecapSettingsSection: View {
    @State private var days = ReturnRecapSettings.days
    @State private var notifies = ReturnRecapSettings.notifies

    public init() {}

    public var body: some View {
        Section {
            Picker("Напомнить, что было", selection: $days) {
                Text("Не напоминать").tag(0)
                ForEach(ReturnRecapSettings.choices.filter { $0 > 0 }, id: \.self) { value in
                    Text("После \(value) дней без книги").tag(value)
                }
            }
            .onChange(of: days) { _, value in
                ReturnRecapSettings.days = value
                if value == 0 { ReturnReminder.cancelAll() }
            }
            Toggle("Уведомление, если давно не читали", isOn: $notifies)
                .disabled(days == 0)
                .onChange(of: notifies) { _, value in
                    ReturnRecapSettings.notifies = value
                    if value {
                        Task {
                            if await !QuoteDigestNotifier.requestPermission() { notifies = false }
                        }
                    } else {
                        ReturnReminder.cancelAll()
                    }
                }
        } header: {
            Text("Напомнить перед чтением")
        } footer: {
            Text("Открываете книгу после перерыва — карточка: на чём остановились, кто встречался недавно, ваши цитаты рядом и короткий пересказ, если модель на устройстве понимает язык книги. Только прочитанное, ни слова дальше.")
        }
    }
}

/// Уведомление «Давно не читали «Название»…» — одно на книгу, ставится при
/// закрытии книги и снимается при открытии. Только если включено.
@MainActor
public enum ReturnReminder {
    static let prefix = "return-recap-"

    /// Центр уведомлений есть только у приложения: в тестах пакета и утилитах
    /// `UNUserNotificationCenter.current()` падает.
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Книгу закрыли: напомнить через порог дней, если не откроют раньше.
    public static func schedule(for record: BookRecord, closedAt: Date = Date()) {
        guard isAvailable else { return }
        let id = prefix + record.id.uuidString
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        guard ReturnRecapSettings.notifies, record.progression > 0.01, record.finishedAt == nil,
              let date = ReturnGap.reminderDate(after: closedAt, threshold: ReturnRecapSettings.days),
              date > closedAt else { return }
        let content = UNMutableNotificationContent()
        content.body = String(localized: "Давно не читали «\(record.title)» — напомнить, на чём остановились?")
        content.userInfo = ["returnBook": record.id.uuidString]
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let request = UNNotificationRequest(identifier: id, content: content,
                                            trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
        center.add(request) { _ in }
    }

    /// Книгу открыли — напоминать незачем.
    public static func cancel(bookID: UUID) {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [prefix + bookID.uuidString])
    }

    public static func cancelAll() {
        guard isAvailable else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }
}
