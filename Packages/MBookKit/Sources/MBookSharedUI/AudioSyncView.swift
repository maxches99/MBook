import MBookLibrary
import MBookReader
import SwiftUI

/// Сопоставление текста с аудиокнигой (ADR-049): что уже сделано и кнопки —
/// начать, пауза, продолжить, заново. Одинаково в проигрывателе, в читалке iOS и на Mac.
public struct AudioSyncStatusView: View {
    let audiobookID: UUID
    let store: LibraryStore
    @State private var center = AudioSyncCenter.shared

    public init(audiobookID: UUID, store: LibraryStore) {
        self.audiobookID = audiobookID
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
            Text("Речь распознаётся на устройстве — звук никуда не отправляется. Часовая книга — несколько минут; прервать можно в любой момент, распознанное не пропадёт.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await center.refresh(audiobookID: audiobookID, store: store) }
    }

    @ViewBuilder
    private var content: some View {
        switch center.phase(for: audiobookID) {
        case .idle:
            Text("Текст ещё не сопоставлен с аудиокнигой. После сопоставления звучащее предложение подсвечивается, а «Слушать» и «Читать с этого места» попадают в то же предложение.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Сопоставить с текстом", systemImage: "waveform.badge.magnifyingglass") { start() }
                .buttonStyle(.borderedProminent)
        case .preparing:
            ProgressView { Text("Готовим распознавание…") }
        case .downloading(let value):
            ProgressView(value: value) { Text("Загружаем модель распознавания речи") }
            pauseButton
        case .recognizing(let value):
            ProgressView(value: value) {
                Text("Распознаём речь: \(value.formatted(.percent.precision(.fractionLength(0))))")
            }
            pauseButton
        case .aligning:
            ProgressView { Text("Сопоставляем с текстом…") }
        case .paused(let value):
            Text("Распознано \(value.formatted(.percent.precision(.fractionLength(0)))) аудиокниги.")
            Button("Продолжить", systemImage: "play.fill") { start() }
                .buttonStyle(.borderedProminent)
        case .ready(let coverage):
            Label("Текст и аудиокнига сопоставлены", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text("В звуке найдено \(coverage.formatted(.percent.precision(.fractionLength(0)))) слов текста.")
                .foregroundStyle(.secondary)
            if coverage < 0.3 {
                Text("Похоже, аудиокнига читает другой текст или другой перевод — подсветка будет неточной.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Сопоставить заново", systemImage: "arrow.clockwise") {
                Task {
                    await center.reset(audiobookID: audiobookID, store: store)
                    start()
                }
            }
        case .unsupported(let message):
            Label(message, systemImage: "exclamationmark.bubble")
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message, _):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("Попробовать снова", systemImage: "arrow.clockwise") { start() }
        }
    }

    private var pauseButton: some View {
        Button("Пауза", systemImage: "pause.fill") { center.pause(audiobookID: audiobookID) }
    }

    private func start() {
        center.start(audiobookID: audiobookID, store: store)
    }
}

/// Лист «Текст и аудиокнига» — из меню читалки.
public struct AudioSyncSheet: View {
    let audiobookID: UUID
    let store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    public init(audiobookID: UUID, store: LibraryStore) {
        self.audiobookID = audiobookID
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                AudioSyncStatusView(audiobookID: audiobookID, store: store)
                    .padding()
            }
            .navigationTitle("Текст и аудиокнига")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 260)
        #endif
    }
}

/// Кнопки «читать и слушать»: назад 15 секунд, пауза, вперёд 30, скорость, таймер, стоп.
public struct ListenAlongControls: View {
    let listen: ListenAlongController

    public init(listen: ListenAlongController) {
        self.listen = listen
    }

    public var body: some View {
        HStack(spacing: 16) {
            Button { listen.skip(by: -AudiobookPlayer.skipBack) } label: { Image(systemName: "gobackward.15") }
                .accessibilityLabel("Назад на 15 секунд")
            Button { listen.togglePlay() } label: {
                Image(systemName: listen.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .accessibilityLabel(listen.isPlaying ? String(localized: "Пауза") : String(localized: "Слушать"))
            Button { listen.skip(by: AudiobookPlayer.skipForward) } label: { Image(systemName: "goforward.30") }
                .accessibilityLabel("Вперёд на 30 секунд")
            if let player = listen.player {
                Menu {
                    ForEach(AudiobookPlayer.rates, id: \.self) { rate in
                        Button(AudiobookPlayerView.rateTitle(rate)) { listen.setRate(rate) }
                    }
                } label: {
                    Text(AudiobookPlayerView.rateTitle(player.rate)).monospacedDigit().frame(minWidth: 38)
                }
                .accessibilityLabel("Скорость")
                .fixedSize()
                SleepTimerMenu(readAloud: player).fixedSize()
                MomentButton()
            }
            Divider().frame(height: 14)
            Button { listen.stop() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Остановить «читать и слушать»")
        }
    }
}
