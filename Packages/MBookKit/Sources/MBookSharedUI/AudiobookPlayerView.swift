import MBookAudio
import MBookDomain
import MBookExport
import MBookLibrary
import MBookReader
import SwiftUI

/// Экран аудиокниги — одинаковый на iPhone, iPad и Mac: обложка, глава,
/// ползунок по главе, ±15/30 секунд, скорость, главы, таймер сна и переход
/// к тексту, если у книги указана аудиоверсия.
public struct AudiobookPlayerView: View {
    @State private var player: AudiobookPlayer
    @State private var cover: Image?
    @State private var showsChapters = false
    @State private var scrubbing: Double?
    @State private var textBook: BookRecord?
    @State private var isSwitching = false
    @State private var showsBookmarks = false
    @Environment(ExportController.self) private var export: ExportController?
    let store: LibraryStore
    let onClose: (() -> Void)?
    /// Открыть другую книгу вместо этой — текст с того же места.
    let onOpenBook: ((BookRecord) -> Void)?

    public init(
        record: BookRecord,
        document: AudiobookDocument,
        store: LibraryStore,
        onClose: (() -> Void)? = nil,
        onOpenBook: ((BookRecord) -> Void)? = nil
    ) {
        _player = State(wrappedValue: AudiobookPlayer(record: record, document: document, store: store))
        self.store = store
        self.onClose = onClose
        self.onOpenBook = onOpenBook
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                artwork
                titles
                scrubber
                transport
                // Уснули под книгу — вернуться туда, где ещё слушали (ADR-096).
                if !player.isPlaying, let offer = SleepCenter.shared.offer(for: player.record.id) {
                    SleepReturnControls(offer: offer) { locator in player.seek(to: locator.audioSeconds) }
                        .font(.footnote.weight(.medium))
                        .buttonStyle(.borderless)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                }
                extras
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(player.record.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть", action: onClose) }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsChapters = true } label: { Label("Главы", systemImage: "list.bullet") }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsBookmarks = true } label: { Label("Закладки", systemImage: "bookmark") }
            }
        }
        .sheet(isPresented: $showsChapters) { chapterList }
        .sheet(isPresented: $showsBookmarks) {
            AudiobookBookmarksView(player: player, store: store, textBook: textBook) { showsBookmarks = false }
        }
        // Диктовка заметки к моменту и плашка «Закладка: …» (ADR-117).
        .overlay(alignment: .bottom) { MomentStatusOverlay().padding(.bottom, 12) }
        .task {
            let data = await store.coverData(for: player.record)
            player.artwork = data
            cover = data.flatMap(Self.image)
            textBook = await store.textBook(forAudiobook: player.record.id)
            await store.markOpened(bookID: player.record.id)
        }
        .onDisappear {
            player.close()
            exportNotes()
        }
    }

    /// Закладки аудиокниги — в автоэкспорт заметок (Obsidian, Notion), как у текста при
    /// закрытии книги: главы — по оглавлению аудиокниги.
    private func exportNotes() {
        guard let export else { return }
        let record = player.record, store = store
        let titles = Dictionary(player.chapters.enumerated().map { ($0.offset, $0.element.title) }, uniquingKeysWith: { a, _ in a })
        Task {
            let annotations = await store.annotations(for: record.id)
            guard !annotations.bookmarks.isEmpty else { return }
            let fresh = await store.book(id: record.id) ?? record
            await export.autoExport(NotesDocument(record: fresh, annotations: annotations, chapterTitles: titles))
        }
    }

    // MARK: - Части экрана

    private var artwork: some View {
        Group {
            if let cover {
                cover.resizable().aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: [.indigo.opacity(0.85), .teal.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .aspectRatio(1, contentMode: .fit)
                    .overlay(Image(systemName: "headphones").font(.system(size: 64)).foregroundStyle(.white.opacity(0.9)))
            }
        }
        .frame(maxHeight: 320)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
        .accessibilityHidden(true)
    }

    private var titles: some View {
        VStack(spacing: 4) {
            Text(player.chapter?.title ?? player.manifest.title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(player.record.authorLine).foregroundStyle(.secondary)
            if let narrator = player.manifest.narrator {
                Text("Читает \(narrator)").font(.footnote).foregroundStyle(.secondary)
            }
            if player.chapters.count > 1 {
                Text("Глава \(player.chapterIndex + 1) из \(player.chapters.count)")
                    .font(.footnote).foregroundStyle(.tertiary)
            }
        }
    }

    /// Ползунок — по текущей главе: в часовой книге шкала всей книги слишком груба.
    private var scrubber: some View {
        let chapter = player.chapter ?? AudioChapter(title: "", start: 0, duration: player.duration)
        let inChapter = scrubbing ?? (player.currentTime - chapter.start)
        return VStack(spacing: 6) {
            Slider(
                value: Binding(get: { min(max(inChapter, 0), max(chapter.duration, 0.1)) }, set: { scrubbing = $0 }),
                in: 0...max(chapter.duration, 0.1)
            ) { editing in
                if !editing, let value = scrubbing {
                    player.seek(to: chapter.start + value)
                    scrubbing = nil
                }
            }
            .accessibilityLabel("Место в главе")
            HStack {
                Text(Self.clock(inChapter))
                Spacer()
                Text(bookRemaining).foregroundStyle(.tertiary)
                Spacer()
                Text("−" + Self.clock(chapter.duration - inChapter))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var bookRemaining: String {
        let left = max(player.duration - player.currentTime, 0) / player.rate
        let percent = player.progression.formatted(.percent.precision(.fractionLength(0)))
        return String(localized: "\(percent) · осталось \(ReadingStats.duration(left))")
    }

    private var transport: some View {
        HStack(spacing: 28) {
            Button { player.previousChapter() } label: { Image(systemName: "backward.end.fill") }
                .accessibilityLabel("Предыдущая глава")
            Button { player.skip(by: -AudiobookPlayer.skipBack) } label: { Image(systemName: "gobackward.15") }
                .accessibilityLabel("Назад на 15 секунд")
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 64))
            }
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityLabel(player.isPlaying ? String(localized: "Пауза") : String(localized: "Слушать"))
            Button { player.skip(by: AudiobookPlayer.skipForward) } label: { Image(systemName: "goforward.30") }
                .accessibilityLabel("Вперёд на 30 секунд")
            Button { player.nextChapter() } label: { Image(systemName: "forward.end.fill") }
                .accessibilityLabel("Следующая глава")
        }
        .font(.title2)
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private var extras: some View {
        VStack(spacing: 16) {
            HStack(spacing: 24) {
                Menu {
                    ForEach(AudiobookPlayer.rates, id: \.self) { rate in
                        Button {
                            player.setRate(rate)
                        } label: {
                            if abs(rate - player.rate) < 0.01 {
                                Label(Self.rateTitle(rate), systemImage: "checkmark")
                            } else {
                                Text(Self.rateTitle(rate))
                            }
                        }
                    }
                } label: {
                    Text(Self.rateTitle(player.rate)).monospacedDigit()
                }
                .accessibilityLabel("Скорость")
                .fixedSize()
                SleepTimerMenu(readAloud: player).fixedSize()
                MomentButton()
                Button { showsChapters = true } label: { Image(systemName: "list.bullet") }
                    .accessibilityLabel("Главы")
            }
            .font(.body.weight(.medium))
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .buttonStyle(.borderless)

            if let textBook, onOpenBook != nil {
                Button {
                    isSwitching = true
                    Task {
                        defer { isSwitching = false }
                        if let fresh = await AudiobookLink.read(from: player, store: store) { onOpenBook?(fresh) }
                    }
                } label: {
                    Label("Читать с этого места", systemImage: "book")
                }
                .buttonStyle(.bordered)
                .disabled(isSwitching)
                .help(Text("Открыть «\(textBook.title)» примерно на том же месте"))
            }

            // Сопоставление с текстом: подсветка предложения и точный переход (ADR-049).
            if textBook != nil {
                GroupBox {
                    AudioSyncStatusView(audiobookID: player.record.id, store: store)
                } label: {
                    Label("Текст и аудиокнига", systemImage: "text.badge.checkmark")
                }
            }
        }
    }

    private var chapterList: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List(Array(player.chapters.enumerated()), id: \.offset) { index, chapter in
                    Button {
                        player.go(toChapter: index)
                        showsChapters = false
                    } label: {
                        HStack {
                            Text(chapter.title)
                                .fontWeight(index == player.chapterIndex ? .semibold : .regular)
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(Self.clock(chapter.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .id(index)
                }
                .onAppear { proxy.scrollTo(player.chapterIndex, anchor: .center) }
            }
            .navigationTitle("Главы")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { showsChapters = false } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }

    // MARK: - Форматы

    static func rateTitle(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    /// «4:05», «1:02:03».
    static func clock(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded(.down)), 0)
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    static func image(_ data: Data) -> Image? {
        #if canImport(UIKit)
        UIImage(data: data).map(Image.init(uiImage:))
        #else
        NSImage(data: data).map(Image.init(nsImage:))
        #endif
    }
}
