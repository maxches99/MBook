import AVFoundation
import MBookAudio
import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI

// «Отметить момент» (ADR-117): кнопка, плашка диктовки, настройки, закладки
// аудиокниги и пометка «голосом» в списках.

/// Кнопка «Отметить момент»; во время диктовки — «Закончить заметку».
public struct MomentButton: View {
    let showsTitle: Bool

    public init(showsTitle: Bool = false) {
        self.showsTitle = showsTitle
    }

    public var body: some View {
        let center = MomentCenter.shared
        let dictating = center.isDictating
        let title = dictating ? String(localized: "Закончить заметку") : String(localized: "Отметить момент")
        let icon = dictating ? "mic.fill" : "bookmark"
        Button {
            Task { await center.mark(source: .button) }
        } label: {
            if showsTitle {
                Label(title, systemImage: icon)
            } else {
                Image(systemName: icon)
                    .foregroundStyle(dictating ? Color.red : Color.primary)
            }
        }
        .accessibilityLabel(title)
        .help(dictating ? Text("Закончить заметку") : Text("Отметить момент: закладка на том, что звучит, и заметка голосом"))
        #if os(iOS)
        // На Mac то же сочетание — в меню «Слушать».
        .keyboardShortcut("d", modifiers: [.command, .shift])
        #endif
    }
}

// MARK: - Плашка

/// Над плеером и читалкой: идёт диктовка — что слышно и кнопки «Готово»/«Отмена»;
/// отметили — короткая плашка с закладкой.
public struct MomentStatusOverlay: View {
    public init() {}

    public var body: some View {
        let center = MomentCenter.shared
        VStack {
            if center.isDictating {
                MomentDictationCard(center: center)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let last = center.last {
                MomentToast(result: last) { center.dismissLast() }
                    .transition(.opacity)
            }
        }
        .animation(.snappy, value: center.phase)
        .animation(.snappy, value: center.last)
    }
}

private struct MomentDictationCard: View {
    let center: MomentCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "mic.fill")
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse, isActive: center.phase == .listening)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if center.phase == .listening, let end = center.listeningEndsAt {
                    Text(timerInterval: Date()...max(end, Date()), countsDown: true)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            MomentLevelBar(level: center.level)
            if !center.transcript.isEmpty {
                Text(center.transcript).font(.callout).lineLimit(4)
            } else if center.phase == .listening {
                Text("Говорите. Заметка закончится на паузе или второй отметкой.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Отмена", role: .cancel) { center.cancelDictation() }
                Spacer()
                Button("Готово") { center.finishDictation() }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
            .disabled(center.phase == .saving)
        }
        .padding(14)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .padding(.horizontal, 16)
    }

    private var title: String {
        switch center.phase {
        case .preparing: String(localized: "Закладка поставлена")
        case .listening: String(localized: "Слушаю заметку")
        case .saving: String(localized: "Сохраняю заметку")
        case .idle: ""
        }
    }
}

private struct MomentLevelBar: View {
    let level: Double

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.red.opacity(0.75))
                        .frame(width: proxy.size.width * min(max(level, 0), 1))
                }
        }
        .frame(height: 4)
        .animation(.linear(duration: 0.1), value: level)
        .accessibilityHidden(true)
    }
}

private struct MomentToast: View {
    let result: MomentResult
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: result.failed ? "exclamationmark.circle" : (result.note == nil ? "bookmark" : "bookmark.fill"))
                .foregroundStyle(result.failed ? Color.orange : Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                if result.failed {
                    Text(result.message ?? "").font(.callout)
                } else {
                    Group {
                        if result.isAudio {
                            Text("Закладка в аудиокниге")
                        } else {
                            Text("Закладка — «\(result.bookTitle)»")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    Text(result.preview).font(.callout).lineLimit(2)
                    if let note = result.note {
                        Label(note, systemImage: "waveform").font(.caption).lineLimit(3)
                    }
                    if let message = result.message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Закрыть")
        }
        .padding(12)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .padding(.horizontal, 16)
        .task(id: "\(result.at.timeIntervalSince1970)|\(result.note ?? "")|\(result.message ?? "")") {
            try? await Task.sleep(for: .seconds(result.message == nil ? 4 : 8))
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }
}

// MARK: - Пометка «голосом» и запись

/// «голосом» у закладки в списках — заметка надиктована (ADR-117).
public struct MomentVoiceBadge: View {
    let voice: VoiceNote

    public init(_ voice: VoiceNote) {
        self.voice = voice
    }

    public var body: some View {
        Label {
            if voice.recordings?.isEmpty == false {
                Text("голосом · запись")
            } else {
                Text("голосом")
            }
        } icon: {
            Image(systemName: "waveform")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}

/// Проигрывание сохранённой записи заметки: одна за раз.
@MainActor
@Observable
public final class MomentRecordingPlayer {
    public static let shared = MomentRecordingPlayer()

    public private(set) var playing: URL?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var ending: Task<Void, Never>?

    public init() {}

    public func toggle(_ url: URL) {
        if playing == url { return stop() }
        stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        self.player = player
        player.play()
        playing = url
        let duration = player.duration
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration + 0.2))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    /// Первая запись закладки, если она есть на этом устройстве.
    public func toggle(_ bookmark: Bookmark, bookID: UUID, store: LibraryStore) async {
        guard let url = await store.voiceRecordings(of: bookmark, bookID: bookID).first else { return }
        toggle(url)
    }

    public func stop() {
        ending?.cancel()
        player?.stop()
        player = nil
        playing = nil
    }
}

// MARK: - Настройки

/// Раздел настроек «Отметить момент».
public struct VoiceMomentSettingsSection: View {
    @State private var after = MomentSettings.after
    @State private var audio = MomentSettings.bookAudio
    @State private var keeps = MomentSettings.keepsRecording
    @State private var language = MomentSettings.language
    @State private var ready: Bool?
    @State private var preparing = false
    @State private var progress = MomentPrepareProgress()
    @State private var message: String?

    public init() {}

    public var body: some View {
        Section {
            Picker("После отметки", selection: $after) {
                Text("Только закладка").tag(MomentAfterMark.bookmark)
                Text("Закладка и заметка голосом").tag(MomentAfterMark.dictate)
            }
            .onChange(of: after) { _, value in MomentSettings.after = value }
            if after == .dictate {
                Picker("Книга, пока говорите", selection: $audio) {
                    Text("Пауза").tag(MomentBookAudio.pause)
                    Text("Тише").tag(MomentBookAudio.duck)
                }
                .onChange(of: audio) { _, value in MomentSettings.bookAudio = value }
                Picker("Язык заметки", selection: $language) {
                    Text("Язык системы").tag(MomentNoteLanguage.system)
                    Text("Язык книги").tag(MomentNoteLanguage.book)
                }
                .onChange(of: language) { _, value in
                    MomentSettings.language = value
                    Task { ready = await MomentCenter.shared.dictationReady() }
                }
                Toggle("Хранить запись голоса", isOn: $keeps)
                    .onChange(of: keeps) { _, value in MomentSettings.keepsRecording = value }
                prepareRow
            }
        } header: {
            Text("Отметить момент")
        } footer: {
            Text(footer)
        }
        .task { ready = await MomentCenter.shared.dictationReady() }
    }

    @ViewBuilder
    private var prepareRow: some View {
        if ready == true && message == nil {
            Label("Микрофон и распознавание готовы", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            Button(action: prepare) {
                HStack {
                    Text("Подготовить микрофон и распознавание")
                    if preparing {
                        Spacer()
                        if let value = progress.value, value > 0 {
                            ProgressView(value: value).frame(width: 80)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }
            .disabled(preparing)
        }
        if let message {
            Text(message).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var footer: String {
        #if os(macOS)
        String(localized: "Закладка на том, что звучит, — кнопкой в плеере, из меню «Слушать» или ⌘⇧D. Заметка распознаётся на этом Mac, без сети; запись голоса хранится, только если включено, — рядом с заметками книги, в «Хранилище» и в резервной копии.")
        #else
        String(localized: "Закладка на том, что звучит, — кнопкой в плеере, с экрана блокировки и из Пункта управления, с часов или командой «Отметь момент в MBook» (Siri, кнопка действия). Заметка распознаётся на iPhone, без сети; запись голоса хранится, только если включено, — рядом с заметками книги, в «Хранилище» и в резервной копии.")
        #endif
    }

    private func prepare() {
        preparing = true
        message = nil
        progress.value = nil
        let holder = progress
        Task {
            let text = await MomentCenter.shared.prepareDictation { value in
                Task { @MainActor in holder.value = value }
            }
            ready = await MomentCenter.shared.dictationReady()
            message = text
            preparing = false
        }
    }
}

@MainActor
@Observable
final class MomentPrepareProgress {
    var value: Double?
}

// MARK: - Закладки аудиокниги

/// Закладки аудиокниги: свои (время и глава) и закладки связанной текстовой книги,
/// которые карта синхронизации знает во времени, — по порядку звучания. Нажатие —
/// перемотка туда.
public struct AudiobookBookmarksView: View {
    let player: AudiobookPlayer
    let store: LibraryStore
    let textBook: BookRecord?
    let done: () -> Void
    @State private var rows: [Row] = []
    @State private var loaded = false
    @State private var recordings = MomentRecordingPlayer.shared
    @State private var editing: Row?
    @State private var draft = ""

    struct Row: Identifiable, Equatable {
        var id: UUID { bookmark.id }
        let bookmark: Bookmark
        let bookID: UUID
        let seconds: Double
        let inText: Bool
        let recording: URL?
    }

    public init(player: AudiobookPlayer, store: LibraryStore, textBook: BookRecord?, done: @escaping () -> Void) {
        self.player = player
        self.store = store
        self.textBook = textBook
        self.done = done
    }

    public var body: some View {
        NavigationStack {
            Group {
                if rows.isEmpty && loaded {
                    ContentUnavailableView {
                        Label("Закладок нет", systemImage: "bookmark")
                    } description: {
                        Text("«Отметить момент» в плеере, на экране блокировки или на часах ставит закладку на том, что звучит.")
                    }
                } else {
                    List(rows) { row in
                        rowView(row)
                    }
                }
            }
            .navigationTitle("Закладки")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово", action: done) }
            }
            .alert("Заметка к закладке", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                TextField("Заметка", text: $draft, axis: .vertical)
                Button("Сохранить") { saveNote() }
                Button("Отмена", role: .cancel) { editing = nil }
            }
        }
        .task(id: MomentCenter.shared.revision) { await load() }
        .onDisappear { recordings.stop() }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 440)
        #endif
    }

    private func rowView(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.bookmark.preview).font(.subheadline).lineLimit(3)
                HStack(spacing: 8) {
                    if row.inText {
                        Text(AudiobookPlayerView.clock(row.seconds)).monospacedDigit()
                        if let textBook { Text("в тексте «\(textBook.title)»").lineLimit(1) }
                    }
                    if let voice = row.bookmark.voice { MomentVoiceBadge(voice) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let note = row.bookmark.note {
                    Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(4)
                }
            }
            Spacer(minLength: 0)
            if let url = row.recording {
                Button {
                    if player.isPlaying { player.pause() }
                    recordings.toggle(url)
                } label: {
                    Image(systemName: recordings.playing == url ? "stop.circle" : "play.circle").font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(recordings.playing == url ? String(localized: "Остановить запись") : String(localized: "Прослушать запись"))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            player.seek(to: row.seconds)
            done()
        }
        .swipeActions {
            Button(role: .destructive) { delete(row) } label: { Label("Удалить", systemImage: "trash") }
            Button { edit(row) } label: { Label("Заметка", systemImage: "square.and.pencil") }
                .tint(.indigo)
        }
        .contextMenu {
            Button { edit(row) } label: { Label("Заметка", systemImage: "square.and.pencil") }
            Button(role: .destructive) { delete(row) } label: { Label("Удалить", systemImage: "trash") }
        }
    }

    private func edit(_ row: Row) {
        draft = row.bookmark.note ?? ""
        editing = row
    }

    private func saveNote() {
        guard let row = editing else { return }
        editing = nil
        let note = draft
        Task {
            await MomentCenter.shared.setNote(note, bookmarkID: row.bookmark.id, bookID: row.bookID, store: store, isText: row.inText)
        }
    }

    private func delete(_ row: Row) {
        if row.recording == recordings.playing { recordings.stop() }
        rows.removeAll { $0.id == row.id }
        Task { await MomentCenter.shared.removeBookmark(row.bookmark.id, bookID: row.bookID, store: store, isText: row.inText) }
    }

    private func load() async {
        var result: [Row] = []
        let audioID = player.record.id
        for bookmark in await store.annotations(for: audioID).bookmarks where bookmark.isAudio {
            let recording = await store.voiceRecordings(of: bookmark, bookID: audioID).first
            result.append(Row(bookmark: bookmark, bookID: audioID, seconds: bookmark.locator.audioSeconds, inText: false,
                              recording: recording))
        }
        if let textBook, let map = await AudioSyncCenter.shared.map(audiobookID: audioID, store: store) {
            for bookmark in await store.annotations(for: textBook.id).bookmarks where !bookmark.isAudio {
                guard let index = map.sentenceIndex(spine: bookmark.spineIndex, offset: bookmark.characterOffset),
                      map.sentences[index].spine == bookmark.spineIndex else { continue }
                let recording = await store.voiceRecordings(of: bookmark, bookID: textBook.id).first
                result.append(Row(bookmark: bookmark, bookID: textBook.id, seconds: map.sentences[index].start, inText: true,
                                  recording: recording))
            }
        }
        rows = result.sorted { $0.seconds < $1.seconds }
        loaded = true
    }
}
