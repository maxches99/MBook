import AVFoundation
import Foundation
import MBookDomain
@testable import MBookSpeech
@testable import MBookTypeset
import Testing

@Suite("Чтение вслух")
struct SpeechTests {
    static func chapter(_ paragraphs: [String], hyphenation: Bool = true) -> TypesetChapter {
        var settings = ReaderSettings()
        settings.hyphenation = hyphenation
        let children = paragraphs.map { DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [.text($0)]) }
        return AttributedBuilder(settings: settings).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children),
            spineIndex: 0, columnWidth: 320, columnHeight: 520, bookLanguage: "ru"
        ))
    }

    @Test("Предложения по порядку, без мягких переносов, диапазоны — в строке вёрстки")
    func sentences() {
        let chapter = Self.chapter([
            "Прошло уже больше месяца с тех пор, как он вернулся. Дождь не прекращался ни на день!",
            "— Ты опять за своё? — спросила она.",
        ])
        let sentences = SentenceSplitter.sentences(in: chapter)
        #expect(sentences.map(\.text) == [
            "Прошло уже больше месяца с тех пор, как он вернулся.",
            "Дождь не прекращался ни на день!",
            "— Ты опять за своё? — спросила она.",
        ])
        let string = chapter.attributed.string as NSString
        #expect(string.contains("\u{00AD}"), "в главе должны быть мягкие переносы")
        for sentence in sentences {
            #expect(!sentence.text.contains("\u{00AD}"))
            // Диапазон указывает ровно на это предложение в строке вёрстки.
            #expect(SentenceSplitter.speakable(string.substring(with: sentence.range)) == sentence.text)
        }
        #expect(zip(sentences, sentences.dropFirst()).allSatisfy { $0.range.location < $1.range.location })
    }

    @Test("Реплика после точки и тире — отдельное предложение")
    func dialogue() {
        let chapter = Self.chapter(["Магнус любил прихвастнуть. – Совсем недавно, – сказал он. Так и было."], hyphenation: false)
        #expect(SentenceSplitter.sentences(in: chapter).map(\.text) == [
            "Магнус любил прихвастнуть.", "– Совсем недавно, – сказал он.", "Так и было.",
        ])
    }

    @Test("С середины предложения читаем с этой позиции, а не с его начала")
    func startMidSentence() {
        let chapter = Self.chapter(["Первое предложение здесь. Второе предложение начинается и продолжается долго."], hyphenation: false)
        let string = chapter.attributed.string as NSString
        let middle = string.range(of: "начинается").location
        let sentences = SentenceSplitter.sentences(in: chapter, from: middle)
        #expect(sentences.first?.text == "начинается и продолжается долго.")
        #expect(sentences.first?.range.location == middle)
        #expect(SentenceSplitter.sentences(in: chapter, from: string.length).isEmpty)
    }

    @Test("Длинный кусок без точек режется по строкам и пробелам, не посреди слова")
    func longPieces() {
        let verse = (1...60).map { "строка стихотворения номер \($0)" }.joined(separator: "\u{2028}")
        let chapter = Self.chapter([verse], hyphenation: false)
        let sentences = SentenceSplitter.sentences(in: chapter)
        #expect(sentences.count > 3)
        #expect(sentences.allSatisfy { $0.range.length <= 400 })
        #expect(sentences.allSatisfy { !$0.text.hasPrefix("трока") && !$0.text.hasSuffix("строк") })
        let total = sentences.reduce(0) { $0 + $1.range.length }
        #expect(total >= (chapter.attributed.string as NSString).length - 1)
    }

    @Test("Скорость: обычная — системная по умолчанию, быстрее и медленнее — в пределах")
    func rate() {
        #expect(Speaker.utteranceRate(1) == AVSpeechUtteranceDefaultSpeechRate)
        #expect(Speaker.utteranceRate(0.75) < AVSpeechUtteranceDefaultSpeechRate)
        #expect(Speaker.utteranceRate(2) > AVSpeechUtteranceDefaultSpeechRate)
        #expect(Speaker.utteranceRate(2.5) <= AVSpeechUtteranceMaximumSpeechRate)
    }
}
