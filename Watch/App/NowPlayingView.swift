import MBookWatchLink
import SwiftUI
import WatchKit

/// Пульт: что звучит на iPhone, пауза, перемотка, скорость, таймер сна,
/// громкость iPhone колёсиком.
struct NowPlayingView: View {
    @Environment(WatchStore.self) private var store
    @State private var showsRates = false
    @State private var showsSleep = false

    var body: some View {
        Group {
            if let playback = store.snapshot.playback {
                player(playback)
            } else {
                ContentUnavailableView {
                    Label("Ничего не звучит", systemImage: "headphones")
                } description: {
                    Text("Включите аудиокнигу или чтение вслух на iPhone")
                }
            }
        }
        // У пульта заголовка нет: экран и так тесный, название книги — первой строкой.
        .navigationTitle(store.snapshot.playback == nil ? String(localized: "Слушаю") : "")
    }

    private func player(_ playback: WatchSnapshot.Playback) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                CoverView(data: playback.cover)
                VStack(alignment: .leading, spacing: 1) {
                    Text(playback.title).font(.headline).lineLimit(1)
                    Text(playback.chapter ?? playback.author)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if playback.kind == .audiobook, let duration = playback.duration, duration > 0 {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let position = playback.position(at: context.date) ?? 0
                    VStack(spacing: 1) {
                        ProgressView(value: min(position, duration), total: duration)
                        HStack {
                            Text(Self.time(position))
                            Spacer()
                            Text("−" + Self.time(duration - position))
                        }
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
            }
            controls(playback)
            CompanionVolume()
                .frame(height: 24)
        }
        .padding(.horizontal, 4)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { showsRates = true } label: {
                    Text(WatchGlance.rate(playback.rate)).font(.footnote.monospacedDigit())
                }
                .accessibilityLabel("Скорость")
                Spacer()
                // «Отметить момент» (ADR-117) — если iPhone его умеет; во время диктовки — закончить.
                if playback.canMarkMoment == true {
                    let dictating = playback.dictating == true
                    Button { store.markMoment() } label: {
                        Image(systemName: dictating ? "mic.fill" : "bookmark")
                            .foregroundStyle(dictating ? Color.red : Color.primary)
                    }
                    .accessibilityLabel(dictating ? Text("Закончить заметку") : Text("Отметить момент"))
                    Spacer()
                }
                Button { showsSleep = true } label: {
                    sleepLabel(playback.sleep)
                        // Слежка за сном идёт — луна подсвечена (ADR-096).
                        .foregroundStyle(store.sleep.isRunning ? Color.indigo : Color.primary)
                }
                .accessibilityLabel("Таймер сна")
            }
        }
        .sheet(isPresented: $showsRates) {
            RateList(playback: playback) { rate in
                store.send(.setRate(rate))
                showsRates = false
            }
        }
        .sheet(isPresented: $showsSleep) {
            SleepList(playback: playback, watcher: store.sleep) { request in
                store.send(.sleep(request))
                showsSleep = false
            }
        }
    }

    private func controls(_ playback: WatchSnapshot.Playback) -> some View {
        let audiobook = playback.kind == .audiobook
        return HStack {
            Button { store.send(.skip(forward: false)) } label: {
                Image(systemName: audiobook ? "gobackward.30" : "backward.fill")
            }
            .accessibilityLabel(audiobook ? "Назад на 30 секунд" : "Предыдущее предложение")
            Spacer()
            Button { store.send(.togglePlay) } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title)
            }
            .accessibilityLabel(playback.isPlaying ? "Пауза" : "Играть")
            Spacer()
            Button { store.send(.skip(forward: true)) } label: {
                Image(systemName: audiobook ? "goforward.30" : "forward.fill")
            }
            .accessibilityLabel(audiobook ? "Вперёд на 30 секунд" : "Следующее предложение")
        }
        .font(.title3)
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func sleepLabel(_ sleep: WatchSnapshot.Sleep?) -> some View {
        switch sleep {
        case .until(let deadline)? where deadline > Date():
            Text(timerInterval: Date()...deadline, countsDown: true)
                .font(.footnote.monospacedDigit())
        case .endOfChapter?:
            Image(systemName: "moon.zzz.fill")
        default:
            Image(systemName: "moon.zzz")
        }
    }

    static func time(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

struct CoverView: View {
    let data: Data?

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "book.closed.fill")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: 32, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// Громкость iPhone колёсиком: системный регулятор часов, управляющий звуком
/// сопряжённого телефона.
struct CompanionVolume: WKInterfaceObjectRepresentable {
    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        WKInterfaceVolumeControl(origin: .companion)
    }

    func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {}
}

private struct RateList: View {
    let playback: WatchSnapshot.Playback
    let choose: (Double) -> Void

    var body: some View {
        List(playback.rates, id: \.self) { rate in
            Button { choose(rate) } label: {
                HStack {
                    Text(WatchGlance.rate(rate))
                    Spacer()
                    if abs(rate - playback.rate) < 0.01 { Image(systemName: "checkmark") }
                }
            }
        }
        .navigationTitle("Скорость")
    }
}

private struct SleepList: View {
    let playback: WatchSnapshot.Playback
    let watcher: SleepWatcher
    let choose: (WatchCommand.SleepRequest) -> Void

    var body: some View {
        List {
            // iPhone следит, не уснул ли слушатель, — часы помогут рукой и пульсом (ADR-096).
            if playback.detectsSleep == true {
                Section {
                    Toggle("Следить за сном", isOn: Binding(get: { watcher.isRunning }, set: { _ in watcher.toggle() }))
                } footer: {
                    if let end = watcher.endsAt, watcher.isRunning {
                        Text("Часы следят до \(end.formatted(date: .omitted, time: .shortened)): рука и пульс — только на iPhone.")
                    } else {
                        Text("Уснёте — iPhone запомнит, где вы ещё слушали. До часа; данные — только на iPhone.")
                    }
                }
            }
            ForEach([15, 30, 45, 60], id: \.self) { minutes in
                Button("\(minutes) минут") { choose(.minutes(minutes)) }
            }
            Button("До конца главы") { choose(.endOfChapter) }
            if playback.sleep != nil {
                Button("Выключить таймер", role: .destructive) { choose(.off) }
            }
        }
        .navigationTitle("Таймер сна")
    }
}
