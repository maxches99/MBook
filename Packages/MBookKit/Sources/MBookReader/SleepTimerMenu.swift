import SwiftUI

/// Таймер сна в плашке чтения вслух: 15–60 минут или до конца главы.
/// Пока таймер идёт — вместо луны обратный отсчёт.
public struct SleepTimerMenu: View {
    let readAloud: ReadAloudController

    public init(readAloud: ReadAloudController) {
        self.readAloud = readAloud
    }

    public var body: some View {
        Menu {
            ForEach([15, 30, 45, 60], id: \.self) { minutes in
                Button("\(minutes) минут") { readAloud.setSleepTimer(.minutes(minutes)) }
            }
            Button("До конца главы") { readAloud.setSleepTimer(.endOfChapter) }
            if readAloud.sleepTimer != nil {
                Divider()
                Button("Выключить таймер", role: .destructive) { readAloud.setSleepTimer(nil) }
            }
        } label: {
            if let deadline = readAloud.sleepDeadline {
                Text(timerInterval: Date()...deadline, countsDown: true)
                    .monospacedDigit()
                    .frame(minWidth: 40)
            } else {
                Image(systemName: readAloud.sleepTimer == .endOfChapter ? "moon.zzz.fill" : "moon.zzz")
            }
        }
        .accessibilityLabel("Таймер сна")
    }
}
