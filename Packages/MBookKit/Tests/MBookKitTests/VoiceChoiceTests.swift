import Foundation
@testable import MBookSpeech
import Testing

@Suite("Голос для чтения вслух")
struct VoiceChoiceTests {
    static let milena = SpeechVoices.Option(id: "ru.milena", name: "Milena", language: "ru-RU", quality: .standard)
    static let katya = SpeechVoices.Option(id: "ru.katya", name: "Katya", language: "ru-RU", quality: .enhanced)
    static let samantha = SpeechVoices.Option(id: "en.samantha", name: "Samantha", language: "en-US", quality: .premium)
    static let bells = SpeechVoices.Option(id: "ru.bells", name: "Bells", language: "ru-RU", quality: .premium, isNovelty: true)
    static let myRussian = SpeechVoices.Option(id: "personal.ru", name: "Макс", language: "ru-RU", quality: .premium, isPersonal: true)
    static let myEnglish = SpeechVoices.Option(id: "personal.en", name: "Max", language: "en-US", quality: .premium, isPersonal: true)
    static let all = [milena, katya, samantha, bells, myRussian, myEnglish]

    @Test("Ключ языка — две буквы, в любом написании")
    func languageKey() {
        #expect(SpeechVoices.languageKey("ru_RU") == "ru")
        #expect(SpeechVoices.languageKey("EN-gb") == "en")
        #expect(SpeechVoices.languageKey("ru") == "ru")
    }

    @Test("Автоматически — лучший обычный голос языка; личный и голоса-шутки сами не выбираются")
    func automatic() {
        #expect(SpeechVoices.pick(preferred: nil, from: Self.all, language: "ru")?.id == Self.katya.id)
        #expect(SpeechVoices.pick(preferred: nil, from: Self.all, language: "en-GB")?.id == Self.samantha.id)
        #expect(SpeechVoices.pick(preferred: nil, from: [Self.myRussian, Self.bells], language: "ru") == nil)
    }

    @Test("Выбранный голос — если он есть и говорит на языке книги")
    func preferred() {
        #expect(SpeechVoices.pick(preferred: Self.milena.id, from: Self.all, language: "ru-RU")?.id == Self.milena.id)
        #expect(SpeechVoices.pick(preferred: Self.myRussian.id, from: Self.all, language: "ru")?.id == Self.myRussian.id)
        // Личный голос записан по-английски — русскую книгу им не читаем.
        #expect(SpeechVoices.pick(preferred: Self.myEnglish.id, from: Self.all, language: "ru")?.id == Self.katya.id)
        // Голос удалили или отозвали доступ к личному — снова автоматически.
        #expect(SpeechVoices.pick(preferred: Self.myRussian.id, from: [Self.milena, Self.katya], language: "ru")?.id == Self.katya.id)
    }
}
