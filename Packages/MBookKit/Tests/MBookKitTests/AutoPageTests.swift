import Foundation
import MBookDomain
@testable import MBookReader
@testable import MBookTypeset
import Testing

@Suite("Автолистание")
struct AutoPageTests {
    @Test("Время страницы — знаки на личный темп")
    func personalPace() {
        // 1200 знаков при 20 знаках в секунду — минута.
        #expect(AutoPageTiming.seconds(characters: 1200, images: 0, charactersPerSecond: 20) == 60)
        // Быстрее на 10 % — темп 22 знака в секунду.
        let faster = AutoPageTiming.seconds(characters: 1100, images: 0, charactersPerSecond: 20, speed: 1.1)
        #expect(abs(faster - 50) < 0.0001)
        let slower = AutoPageTiming.seconds(characters: 900, images: 0, charactersPerSecond: 20, speed: 0.9)
        #expect(abs(slower - 50) < 0.0001)
    }

    @Test("Темпа ещё нет — темп по умолчанию")
    func defaultPace() {
        let pace = AutoPageTiming.defaultCharactersPerSecond
        #expect(AutoPageTiming.seconds(characters: 900, images: 0, charactersPerSecond: nil) == 900 / pace)
        // Нулевой темп из испорченной статистики — тоже по умолчанию, а не деление на ноль.
        #expect(AutoPageTiming.seconds(characters: 900, images: 0, charactersPerSecond: 0) == 900 / pace)
    }

    @Test("Картинка — фиксированное время, от темпа не зависит")
    func images() {
        let text = AutoPageTiming.seconds(characters: 600, images: 0, charactersPerSecond: 20)
        let withImage = AutoPageTiming.seconds(characters: 600, images: 1, charactersPerSecond: 20)
        #expect(withImage - text == AutoPageTiming.secondsPerImage)
        let fasterWithImage = AutoPageTiming.seconds(characters: 600, images: 1, charactersPerSecond: 20, speed: 1.5)
        let fasterText = AutoPageTiming.seconds(characters: 600, images: 0, charactersPerSecond: 20, speed: 1.5)
        #expect(fasterWithImage - fasterText == AutoPageTiming.secondsPerImage)
        // Страница-картинка без текста: две картинки — вдвое дольше одной.
        #expect(AutoPageTiming.seconds(characters: 0, images: 2, charactersPerSecond: 20) == 2 * AutoPageTiming.secondsPerImage)
    }

    @Test("Не быстрее пролистывания и не дольше предела простоя статистики")
    func bounds() {
        #expect(AutoPageTiming.seconds(characters: 10, images: 0, charactersPerSecond: 20) == AutoPageTiming.minimumSeconds)
        #expect(AutoPageTiming.seconds(characters: 0, images: 0, charactersPerSecond: nil) == AutoPageTiming.minimumSeconds)
        #expect(AutoPageTiming.seconds(characters: 100_000, images: 0, charactersPerSecond: 5) == AutoPageTiming.maximumSeconds)
        #expect(AutoPageTiming.maximumSeconds < 4 * 60, "страница дольше предела простоя выпала бы из статистики")
        #expect(AutoPageTiming.minimumSeconds >= 3, "быстрее 3 секунд статистика считает пролистыванием")
    }

    @Test("Знаки страницы — без мягких переносов и без картинок")
    func pageContent() {
        let text = "Прошло уже больше месяца с тех пор, как он вернулся. Дождь не прекращался ни на день."
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(text)]),
            .image(ResourceRef("рисунок"), alt: nil, intrinsicSize: nil),
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(text)]),
        ])
        var settings = ReaderSettings()
        settings.hyphenation = true
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 200, columnHeight: 500,
            imageSizes: ["рисунок": CGSize(width: 100, height: 100)], bookLanguage: "ru"
        ))
        #expect((chapter.attributed.string as NSString).contains("\u{00AD}"), "в главе должны быть мягкие переносы")
        #expect(chapter.images.count == 1)

        let whole = AutoPageTiming.content(of: chapter, in: NSRange(location: 0, length: chapter.length))
        #expect(whole.images == 1)
        #expect(whole.characters == chapter.plainLength - 1)
        #expect(whole.characters >= text.count * 2)

        // Первый абзац без картинки.
        let first = AutoPageTiming.content(of: chapter, in: NSRange(location: 0, length: chapter.images.keys.min()!))
        #expect(first.images == 0)
        #expect(first.characters >= text.count)
        #expect(first.characters < whole.characters)
    }
}
