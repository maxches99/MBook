@preconcurrency import AVFoundation
import Foundation

/// Короткие сигналы диктовки (ADR-117): «говорите», «записал», «не вышло». Свои, а не
/// системные звуки: системные молчат при выключенном звонке, а слушают книгу как раз
/// в наушниках с выключенным звонком. Звук собирается в памяти — WAV, 16 бит, моно.
public enum MomentTone: Sendable {
    case start
    case done
    case failed

    /// Ноты: частота, длительность в секундах.
    var notes: [(frequency: Double, seconds: Double)] {
        switch self {
        case .start: [(660, 0.09), (880, 0.12)]
        case .done: [(880, 0.09), (660, 0.12)]
        case .failed: [(440, 0.12), (0, 0.06), (440, 0.12)]
        }
    }

    public var duration: Double { notes.reduce(0) { $0 + $1.seconds } }

    /// WAV целиком: заголовок RIFF и отсчёты. Частота 0 — пауза. Края каждой ноты —
    /// плавные (8 мс), чтобы не щёлкало.
    public static func wav(notes: [(frequency: Double, seconds: Double)], sampleRate: Int = 22_050, volume: Double = 0.35) -> Data {
        var samples: [Int16] = []
        for note in notes {
            let count = Int((note.seconds * Double(sampleRate)).rounded())
            let fade = max(1, min(count / 2, Int(0.008 * Double(sampleRate))))
            for index in 0..<count {
                guard note.frequency > 0 else { samples.append(0); continue }
                let envelope = min(1, Double(index) / Double(fade), Double(count - 1 - index) / Double(fade))
                let value = sin(2 * .pi * note.frequency * Double(index) / Double(sampleRate)) * volume * max(envelope, 0)
                samples.append(Int16((value * Double(Int16.max)).rounded()))
            }
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let payload = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + payload))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(payload))
        for sample in samples { append(sample) }
        return data
    }

    public var wav: Data { Self.wav(notes: notes) }
}

/// Проигрыватель сигналов: держит плеер, пока звучит.
@MainActor
final class MomentTonePlayer {
    private var player: AVAudioPlayer?

    /// Сыграть и дождаться конца (с запасом), чтобы микрофон не записал сигнал.
    func play(_ tone: MomentTone) async {
        guard let player = try? AVAudioPlayer(data: tone.wav) else { return }
        self.player = player
        player.play()
        try? await Task.sleep(for: .milliseconds(Int(tone.duration * 1000) + 60))
        if self.player === player { self.player = nil }
    }
}
