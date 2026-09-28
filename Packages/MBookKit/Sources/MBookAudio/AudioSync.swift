import Foundation

/// Слово, распознанное в аудиокниге: текст как его услышал распознаватель и
/// где оно звучит — в секундах от начала всей книги.
public struct RecognizedWord: Codable, Hashable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }

    enum CodingKeys: String, CodingKey {
        case text = "w", start = "s", end = "e"
    }
}

/// Распознанный текст аудиокниги — промежуточный итог выравнивания. Зависит только
/// от звука, поэтому лежит рядом с файлами аудиокниги и переживает смену текстовой
/// книги. Распознавание идёт кусками по порядку; `nextChunk` — с какого куска
/// продолжать после паузы, закрытия приложения или ошибки.
public struct AudioTranscript: Codable, Sendable {
    public var audioHash: String
    public var locale: String
    public var engine: String
    public var chunkSeconds: Double
    public var nextChunk: Int
    public var words: [RecognizedWord]

    public init(audioHash: String, locale: String, engine: String, chunkSeconds: Double, nextChunk: Int = 0, words: [RecognizedWord] = []) {
        self.audioHash = audioHash
        self.locale = locale
        self.engine = engine
        self.chunkSeconds = chunkSeconds
        self.nextChunk = nextChunk
        self.words = words
    }
}

/// Кусок распознавания: файл аудиокниги и отрезок в нём.
public struct AudioChunk: Hashable, Sendable {
    public var track: Int
    /// Секунды внутри файла.
    public var from: Double
    public var to: Double

    /// Куски по порядку файлов. Длина — `seconds`, последний кусок файла короче.
    public static func plan(_ manifest: AudiobookManifest, seconds: Double) -> [AudioChunk] {
        var chunks: [AudioChunk] = []
        for (index, track) in manifest.tracks.enumerated() where track.duration > 0 {
            var from = 0.0
            while from < track.duration - 0.05 {
                let to = min(from + seconds, track.duration)
                chunks.append(AudioChunk(track: index, from: from, to: to))
                from = to
            }
        }
        return chunks
    }
}

/// Карта синхронизации текста и аудиокниги: для каждого прочитанного чтецом
/// предложения текста — где оно звучит. Предложения идут в порядке текста, и
/// время у них не убывает, поэтому искать можно в обе стороны делением пополам.
/// Предложений, которых в звуке нет (титульный лист, примечания, пропуски
/// чтеца), в карте нет.
public struct AudioSyncMap: Codable, Sendable, Equatable {
    public struct Sentence: Codable, Hashable, Sendable {
        /// Глава текста.
        public var spine: Int
        /// Смещение и длина — в знаках текста главы без переносов (как у `ReadingLocator`).
        public var offset: Int
        public var length: Int
        /// Секунды от начала аудиокниги.
        public var start: Double
        public var end: Double

        public init(spine: Int, offset: Int, length: Int, start: Double, end: Double) {
            self.spine = spine
            self.offset = offset
            self.length = length
            self.start = start
            self.end = end
        }

        enum CodingKeys: String, CodingKey {
            case spine = "c", offset = "o", length = "l", start = "s", end = "e"
        }
    }

    public static let currentVersion = 1

    public var version: Int
    /// Какую книгу и какой звук сопоставляли: другой текст — другая карта.
    public var textHash: String
    public var audioHash: String
    public var locale: String
    /// Доля слов текста, найденных в звуке.
    public var coverage: Double
    public var createdAt: Date
    public var sentences: [Sentence]
    /// Нарезка текста на главы (`BookRecord.spineVersion`), в которой записаны
    /// `spine` и `offset`: в другой нарезке карта строится заново (ADR-061).
    public var textSpine: Int?

    public init(textHash: String, audioHash: String, locale: String, coverage: Double, createdAt: Date = Date(),
                sentences: [Sentence], textSpine: Int? = nil) {
        version = Self.currentVersion
        self.textSpine = textSpine
        self.textHash = textHash
        self.audioHash = audioHash
        self.locale = locale
        self.coverage = coverage
        self.createdAt = createdAt
        self.sentences = sentences
    }

    /// Предложение, которое звучит в `seconds`: последнее начавшееся. В паузе между
    /// предложениями и во вставке чтеца подсветка стоит на прошлом.
    public func sentenceIndex(at seconds: Double) -> Int? {
        guard let first = sentences.first, seconds >= first.start - 0.3 else { return nil }
        var low = 0, high = sentences.count
        while low < high {
            let middle = (low + high) / 2
            if sentences[middle].start <= seconds + 0.05 { low = middle + 1 } else { high = middle }
        }
        return max(low - 1, 0)
    }

    /// Предложение с этим местом текста или, если оно в карту не попало, ближайшее
    /// после него — оттуда и слушать.
    public func sentenceIndex(spine: Int, offset: Int) -> Int? {
        var low = 0, high = sentences.count
        // Первое предложение, которое кончается после `offset` (в порядке текста).
        while low < high {
            let middle = (low + high) / 2
            let sentence = sentences[middle]
            if sentence.spine < spine || (sentence.spine == spine && sentence.offset + sentence.length <= offset) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low < sentences.count ? low : (sentences.isEmpty ? nil : sentences.count - 1)
    }

    /// Секунды аудиокниги для места в тексте.
    public func seconds(spine: Int, offset: Int) -> Double? {
        sentenceIndex(spine: spine, offset: offset).map { sentences[$0].start }
    }

    /// Предложения главы — сколько их в карте: по нулю видно, что главу чтец не читал.
    public func sentenceCount(spine: Int) -> Int {
        sentences.reduce(0) { $0 + ($1.spine == spine ? 1 : 0) }
    }
}
