import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookReader
@testable import MBookTypeset

@Suite("Комментарий к классике: реалии, чины, меры, деньги (ADR-120)")
struct RealiaTests {
    struct StubLemmatizer: WordLemmatizer {
        var map: [String: String] = [:]
        func lemmas(in text: String, at ranges: [NSRange], language: String) -> [String?] {
            let string = text as NSString
            return ranges.map { map[string.substring(with: $0).lowercased()] }
        }
    }

    static func dictionary() throws -> RealiaDictionary {
        try #require(RealiaDictionary.bundled)
    }

    static func matcher(lemmas: [String: String] = [:]) throws -> RealiaMatcher {
        RealiaMatcher(dictionary: try dictionary(), lemmatizer: StubLemmatizer(map: lemmas))
    }

    static func ids(_ text: String, lemmas: [String: String] = [:]) throws -> [String] {
        try matcher(lemmas: lemmas).matches(in: text).map(\.entryID)
    }

    // MARK: - Словарь

    @Test("Словарь загружается: сотни статей во всех разделах, ключи уникальны, поля заполнены")
    func bundledDictionary() throws {
        let dictionary = try Self.dictionary()
        #expect(dictionary.entries.count >= 400)
        #expect(Set(dictionary.entries.map(\.id)).count == dictionary.entries.count)
        for section in RealiaSection.allCases {
            #expect(dictionary.entries.contains { $0.section == section }, "раздел \(section.rawValue) пуст")
        }
        for entry in dictionary.entries {
            #expect(!entry.explanation.isEmpty && entry.explanation.count < 420, "пояснение «\(entry.title)»")
            #expect((1...3).contains(entry.familiarity))
            if let since = entry.since, let until = entry.until { #expect(since < until, "годы «\(entry.title)»") }
            if entry.section == .money, let money = entry.money, let kopecks = money.kopecks { #expect(kopecks > 0) }
        }
        #expect(dictionary.ambiguousForms.isEmpty, "одна форма у двух статей: \(dictionary.ambiguousForms)")
        #expect(dictionary.formCount > 5000)
    }

    @Test("Формы не задевают стоп-слова: омоним сам по себе не размечается никогда")
    func stopWordsNeverStandAlone() throws {
        let dictionary = try Self.dictionary()
        for (first, phrases) in dictionary.phrases {
            for phrase in phrases where phrase.words.count == 1 {
                #expect(!dictionary.stopWords.contains(first), "однословная форма «\(first)» в стоп-листе")
            }
        }
        #expect(try Self.ids("Душа его болела, и мера терпения кончилась; лира молчала, четверть часа прошла.").isEmpty)
        // Лемматизатор подсказал омоним — всё равно нет.
        #expect(try Self.ids("Он вспомнил о душеньке.", lemmas: ["душеньке": "душа"]).isEmpty)
    }

    @Test("Разбор: наборы окончаний, перечни, сочетания, годы, флаги и ошибки")
    func parser() throws {
        let text = """
        %A = |а|у
        ! мера
        [length]
        верста | верст%A, вёрст | -1918 | m=1066.8 | 2 | Мера пути.
        [money]
        синенькая | синеньк(ая|ую) | 1769- | kop=500; cur=paper; alone | 1 | Пятирублёвая бумажка.
        [ranks]
        тайный советник | тайн(ый|ого) советник%A | 1724-1917 | class=3; track=civil | 1 | Чин III класса.
        """
        let dictionary = try RealiaDictionary.parse(text)
        #expect(dictionary.entries.map(\.title) == ["верста", "синенькая", "тайный советник"])
        let versta = try #require(dictionary.entry("верста"))
        #expect(versta.measure == RealiaMeasure(kind: .length, value: 1066.8, isApproximate: false))
        #expect(versta.era == "до 1918 года")
        #expect(versta.isCurrent(in: 1850) && !versta.isCurrent(in: 1930))
        let note = try #require(dictionary.entry("синенькая"))
        #expect(note.standsAlone && note.money?.currency == .paper && note.money?.kopecks == 500 && note.era == "с 1769 года")
        let rank = try #require(dictionary.entry("тайный советник"))
        #expect(rank.rank == RealiaRank(classes: 3...3, after1884: nil, track: .civil) && rank.era == "1724–1917")
        let forms = Set(dictionary.phrases.values.flatMap { $0 }.map { $0.words.joined(separator: " ") })
        #expect(forms.isSuperset(of: ["верста", "версту", "верст", "синенькую", "тайного советника", "тайный советник"]))
        #expect(!forms.contains("версты"), "только окончания из набора")
        #expect(!forms.contains("вёрст"), "ё сведена к е")

        #expect(throws: RealiaDictionary.ParseError.self) { try RealiaDictionary.parse("! мера\n[length]\nмера | мер(а|ы) | | | 1 | x") }
        #expect(throws: RealiaDictionary.ParseError.self) { try RealiaDictionary.parse("[length]\nаршин | аршин%Q | | | 1 | x") }
        #expect(throws: RealiaDictionary.ParseError.self) { try RealiaDictionary.parse("[length]\nаршин | аршин | | 1 | x") }
        #expect(throws: RealiaDictionary.ParseError.self) { try RealiaDictionary.parse("[length]\nаршин | аршин | | foo=1 | 1 | x") }
        #expect(throws: RealiaDictionary.ParseError.self) { try RealiaDictionary.parse("[length]\nаршин | | | | 1 | x\nаршин | | | | 1 | y") }
    }

    @Test("Меры: точные метрические значения и соотношения между ними")
    func measures() throws {
        let dictionary = try Self.dictionary()
        func value(_ id: String) throws -> Double { try #require(dictionary.entry(id)?.measure?.value, "\(id)") }
        #expect(try value("верста") == 1066.8)
        #expect(try value("сажень") == 2.1336)
        #expect(try value("аршин") == 0.7112)
        #expect(try value("вершок") == 0.04445)
        #expect(try value("пуд") == 16.3805)
        #expect(try value("фунт") == 0.40951)
        #expect(try value("золотник") == 0.0042658)
        #expect(try value("ведро") == 12.2994)
        #expect(try value("десятина") == 10_925)
        #expect(abs(try value("верста") / value("сажень") - 500) < 1e-9)
        #expect(abs(try value("сажень") / value("аршин") - 3) < 1e-9)
        #expect(abs(try value("аршин") / value("вершок") - 16) < 1e-9)
        #expect(abs(try value("пуд") / value("фунт") - 40) < 0.01)
        #expect(abs(try value("фунт") / value("золотник") - 96) < 0.01)
        #expect(abs(try value("ведро") / value("штоф") - 10) < 1e-6)
        #expect(abs(try value("ведро") / value("чарка") - 100) < 1e-6)
        #expect(abs(try value("четверть ржи") / value("четверик") - 8) < 0.01)
        #expect(abs(try value("четверик") / value("гарнец") - 8) < 0.01)
        #expect(abs(try value("десятина") / value("квадратная сажень") - 2400) < 0.5)
        #expect(abs(try value("берковец") / value("пуд") - 10) < 1e-9)
    }

    // MARK: - Сопоставление

    @Test("«Мёртвые души»: бричка, подполковники, штабс-капитаны, помещики и «души крестьян»")
    func deadSouls() throws {
        let text = "В ворота гостиницы губернского города NN въехала довольно красивая рессорная небольшая бричка, "
            + "в какой ездят холостяки: отставные подполковники, штабс-капитаны, помещики, имеющие около сотни душ крестьян, — "
            + "словом, все те, которых называют господами средней руки."
        let matches = try Self.matcher().matches(in: text)
        let ids = matches.map(\.entryID)
        #expect(Set(ids).isSuperset(of: ["бричка", "подполковник", "штабс-капитан", "помещик", "ревизская душа"]))
        #expect(!ids.contains("капитан"), "штабс-капитан — одно слово, а не капитан")
        let souls = try #require(matches.first { $0.entryID == "ревизская душа" })
        #expect(souls.surface == "душ крестьян")
        let staff = try #require(matches.first { $0.entryID == "штабс-капитан" })
        #expect((text as NSString).substring(with: staff.range) == "штабс-капитаны")
    }

    @Test("«Онегин»: барщина, оброк, ключница; «душа» без пары — не реалия")
    func onegin() throws {
        let text = """
        Ярем он барщины старинной
        Оброком лёгким заменил;
        И раб судьбу благословил.
        Где деревенский старожил
        Лет сорок с ключницей бранился.
        Душа ждала… кого-нибудь.
        """
        let ids = try Self.ids(text)
        #expect(Set(ids).isSuperset(of: ["барщина", "оброк", "ключница"]))
        #expect(!ids.contains("ревизская душа"))
    }

    @Test("«Война и мир»: фрейлина; год «1805» — не количество")
    func warAndPeace() throws {
        let text = "Так говорила в июле 1805 года известная Анна Павловна Шерер, фрейлина и приближенная императрицы Марии Феодоровны."
        let matches = try Self.matcher().matches(in: text)
        #expect(matches.map(\.entryID).contains("фрейлина"))
        #expect(matches.allSatisfy { $0.quantity == nil })
    }

    @Test("Самое длинное сочетание побеждает: «действительный статский советник» — одна реалия")
    func longestMatch() throws {
        let matches = try Self.matcher().matches(in: "Он был действительный статский советник и кавалер.")
        #expect(matches.map(\.entryID) == ["действительный статский советник"])
        #expect(matches.first?.surface == "действительный статский советник")
        // Сочетание не тянется через знак препинания.
        #expect(try Self.ids("Он был действительный. Статский советник пришёл.") == ["статский советник"])
    }

    @Test("Омонимы: «фунт стерлингов», «синенькая ленточка», «Катенька», имя с заглавной")
    func homonyms() throws {
        #expect(try Self.ids("Он задолжал десять фунтов стерлингов.").isEmpty)
        #expect(try Self.ids("Купил два фунта чаю.") == ["фунт"])
        #expect(try Self.ids("На ней была синенькая ленточка.").isEmpty)
        #expect(try Self.ids("Он дал ему синенькую.") == ["синенькая"])
        #expect(try Self.ids("Катенька вошла. Пришла и Катенька.").isEmpty)
        #expect(try Self.ids("Отдал за неё катеньку, не торгуясь.") == ["катенька"])
        #expect(try Self.ids("Он позвал Капитана к себе.").isEmpty, "с заглавной посреди фразы — прозвище")
        #expect(try Self.ids("Капитан вошёл.") == ["капитан"], "в начале фразы — реалия")
        #expect(try Self.ids("ГЛАВА ПЕРВАЯ. БРИЧКА").isEmpty, "заголовки заглавными — нет")
    }

    @Test("Лемма добирает формы, которых нет в перечне; стоп-лист сильнее леммы")
    func lemmaFallback() throws {
        #expect(try Self.ids("На нём был старый армячишко.", lemmas: ["армячишко": "армяк"]) == ["армяк"])
        #expect(try Self.ids("На нём был старый армячишко.").isEmpty, "без леммы — только перечень")
        // Лемма не трогает слово, которое уже нашлось по перечню.
        #expect(try Self.ids("Пришёл ямщик.", lemmas: ["ямщик": "бричка"]) == ["ямщик"])
    }

    @Test("Лемматизатор системы понимает русский (NLTagger .lemma)")
    func systemLemmasRussian() {
        let text = "Ямщики везли червонцы и вёрсты считали."
        let string = text as NSString
        let words = ["Ямщики", "червонцы", "вёрсты"].map { string.range(of: $0) }
        let lemmas = SystemLemmatizer().lemmas(in: text, at: words, language: "ru").map { $0.map(RealiaDictionary.normalize) }
        #expect(lemmas == ["ямщик", "червонец", "верста"])
    }

    @Test("Количество: цифры, слова, составные числа, полтора и «пол-»")
    func quantities() throws {
        func quantity(_ text: String) throws -> Double? { try Self.matcher().matches(in: text).first?.quantity }
        #expect(try quantity("Проехали пять вёрст.") == 5)
        #expect(try quantity("Отрезал двадцать пять аршин сукна.") == 25)
        #expect(try quantity("Купил две тысячи пудов.") == 2000)
        #expect(try quantity("Отмерил полтора аршина.") == 1.5)
        #expect(try quantity("До станции 10 вёрст.") == 10)
        #expect(try quantity("Осталось полверсты.") == 0.5)
        #expect(try quantity("Взял пол-аршина.") == 0.5)
        #expect(try quantity("Шёл по версте.") == nil)
        let half = try #require(try Self.matcher().matches(in: "Осталось полверсты.").first)
        #expect(half.entryID == "верста" && half.surface == "полверсты")
        let five = try #require(try Self.matcher().matches(in: "Проехали пять вёрст.").first)
        #expect(five.quantitySurface == "пять" && five.surface == "вёрст")
    }

    // MARK: - Плотность, повторы, скрытые

    @Test("Разметка: только первое вхождение в главе, плотность по известности, скрытые слова")
    func selection() throws {
        let dictionary = try Self.dictionary()
        let text = "Бричка стояла у крыльца. Отмерили аршин сукна за рубль. Потом бричка уехала, а аршин остался."
        let matches = try Self.matcher().matches(in: text)
        func marked(_ density: Int, hidden: Set<String> = []) -> [String] {
            RealiaSelection.marks(matches, dictionary: dictionary, density: density, hidden: hidden).map(\.entryID)
        }
        #expect(matches.filter { $0.entryID == "бричка" }.count == 2)
        #expect(marked(1) == ["бричка"])
        #expect(marked(2) == ["бричка", "аршин"])
        #expect(marked(3) == ["бричка", "аршин", "рубль"])
        #expect(marked(3, hidden: ["бричка"]) == ["аршин", "рубль"])
        let first = try #require(RealiaSelection.marks(matches, dictionary: dictionary, density: 1, hidden: []).first)
        #expect(first.plainOffset == 0, "размечено первое вхождение")
    }

    // MARK: - Пересчёт

    @Test("Пересчёт мер: точно для одной единицы, округлённо для нескольких")
    func conversion() throws {
        let dictionary = try Self.dictionary()
        func measure(_ id: String) throws -> RealiaMeasure { try #require(dictionary.entry(id)?.measure) }
        let nbsp = "\u{00A0}"
        #expect(RealiaConversion.exact(try measure("верста")) == "1,0668\(nbsp)км")
        #expect(RealiaConversion.exact(try measure("аршин")) == "0,7112\(nbsp)м")
        #expect(RealiaConversion.exact(try measure("пуд")) == "16,3805\(nbsp)кг")
        #expect(RealiaConversion.exact(try measure("фунт")) == "409,51\(nbsp)г")
        #expect(RealiaConversion.exact(try measure("вершок")) == "4,445\(nbsp)см")
        #expect(RealiaConversion.exact(try measure("ведро")) == "12,2994\(nbsp)л")
        #expect(RealiaConversion.exact(try measure("десятина")) == "1,0925\(nbsp)га")
        #expect(RealiaConversion.exact(try measure("косая сажень")).hasPrefix("≈"))
        #expect(RealiaConversion.approximate(try measure("верста"), quantity: 5) == "5,33\(nbsp)км")
        #expect(RealiaConversion.approximate(try measure("пуд"), quantity: 2000) == "32,8\(nbsp)т")
        #expect(RealiaConversion.approximate(try measure("аршин"), quantity: 2) == "1,42\(nbsp)м")
        #expect(RealiaConversion.number(2000, fraction: 0) == "2\(nbsp)000")
        #expect(RealiaConversion.number(1.5, fraction: 2) == "1,5")
        #expect(RealiaConversion.number(0.999, fraction: 2) == "1")
        #expect(RealiaConversion.money(kopecks: 515) == "5\(nbsp)руб. 15\(nbsp)коп.")
        #expect(RealiaConversion.money(kopecks: 0.5) == "½\(nbsp)коп.")
        #expect(RealiaConversion.money(kopecks: 1000) == "10\(nbsp)руб.")
    }

    @Test("Деньги: курс ассигнаций по году книги, номинал после 1897 года, оценка «на наши» по периодам")
    func money() throws {
        #expect(RealiaMoneyMath.assignationRate(year: 1780) == 1)
        #expect(RealiaMoneyMath.assignationRate(year: 1795) == 1.5)
        #expect(RealiaMoneyMath.assignationRate(year: 1805) == 2)
        #expect(RealiaMoneyMath.assignationRate(year: 1842) == 3.5)
        #expect(RealiaMoneyMath.assignationRate(year: nil) == nil)

        let assignation = RealiaMoney(kopecks: 100, kopecks1897: nil, currency: .assign)
        let silver = try #require(RealiaMoneyMath.silverKopecks(assignation, year: 1842))
        #expect(abs(silver - 100 / 3.5) < 1e-9)
        let paper = RealiaMoney(kopecks: 500, kopecks1897: nil, currency: .paper)
        #expect(RealiaMoneyMath.silverKopecks(paper, year: 1870) == 500, "после 1849 года — кредитный билет")
        #expect(abs((RealiaMoneyMath.silverKopecks(paper, year: 1830) ?? 0) - 500 / 3.5) < 1e-9)

        let imperial = try #require(try Self.dictionary().entry("империал")?.money)
        #expect(RealiaMoneyMath.nominal(imperial, year: 1850) == 1000)
        #expect(RealiaMoneyMath.nominal(imperial, year: 1900) == 1500)

        let early = try #require(RealiaMoneyMath.estimate(silverKopecks: 100, year: 1842))
        #expect(early.low == 2000 && early.high == 3000 && early.period == .firstHalf && !early.isAssumedPeriod)
        let middle = try #require(RealiaMoneyMath.estimate(silverKopecks: 100, year: 1869))
        #expect(middle.low == 1400 && middle.high == 2100)
        let late = try #require(RealiaMoneyMath.estimate(silverKopecks: 100, year: 1913))
        #expect(late.low == 1400 && late.high == 1800)
        #expect(RealiaMoneyMath.estimate(silverKopecks: 100, year: 1780) == nil, "XVIII век — без оценки")
        let unknown = try #require(RealiaMoneyMath.estimate(silverKopecks: 100, year: nil))
        #expect(unknown.isAssumedPeriod && unknown.period == .firstHalf)
        #expect(RealiaMoneyMath.estimate(silverKopecks: 1, year: 1842)?.text == "≈\u{00A0}20–30\u{00A0}₽")
        #expect(RealiaMoneyMath.roundSignificant(2184) == 2200)
    }

    @Test("Карточка: пересчёт количества, ассигнации в серебре, класс и обращение")
    func facts() throws {
        let dictionary = try Self.dictionary()
        let ladder = RankLadder.make(dictionary: dictionary, year: 1842)
        let match = try #require(try Self.matcher().matches(in: "Проехали пять вёрст.").first)
        let versta = try #require(dictionary.entry("верста"))
        let facts = RealiaFacts.make(entry: versta, match: match, year: 1842, ladder: ladder)
        #expect(facts.exact == "1 верста = 1,0668\u{00A0}км")
        #expect(facts.quantity == "пять вёрст ≈ 5,33\u{00A0}км")

        let note = try #require(dictionary.entry("ассигнация"))
        let money = RealiaFacts.make(entry: note, match: nil, year: 1842, ladder: ladder)
        #expect(money.rate == "3,5 : 1")
        #expect(money.silver == "≈ 28,6\u{00A0}коп. серебром")
        #expect(money.perRuble && money.today != nil)

        let captain = try #require(dictionary.entry("капитан"))
        let rank = RealiaFacts.make(entry: captain, match: nil, year: 1842, ladder: ladder)
        #expect(rank.rankClass == 9 && rank.rankClassAfter1884 == 8 && rank.address == "ваше благородие")
        let later = RealiaFacts.make(entry: captain, match: nil, year: 1900, ladder: RankLadder.make(dictionary: dictionary, year: 1900))
        #expect(later.rankClass == 8 && later.rankClassAfter1884 == nil && later.address == "ваше высокоблагородие")
        let corporal = try #require(dictionary.entry("унтер-офицер"))
        #expect(RealiaFacts.make(entry: corporal, match: nil, year: 1842, ladder: ladder).outsideTable)
    }

    // MARK: - Табель о рангах

    @Test("Табель о рангах: 14 классов, реформа 1884 года, обращения")
    func ladder() throws {
        let dictionary = try Self.dictionary()
        let before = RankLadder.make(dictionary: dictionary, year: 1842)
        #expect(before.rows.map(\.rankClass) == Array(1...14))
        func row(_ ladder: RankLadder, _ value: Int) -> RankLadder.Row { ladder.rows[value - 1] }
        #expect(row(before, 1).civil.contains("канцлер") && row(before, 1).military.contains("генерал-фельдмаршал"))
        #expect(row(before, 4).civil.contains("действительный статский советник") && row(before, 4).court.contains("камергер"))
        #expect(row(before, 8).military.contains("майор") && row(before, 8).civil.contains("коллежский асессор"))
        #expect(row(before, 9).military.contains("капитан") && row(before, 9).civil.contains("титулярный советник"))
        #expect(row(before, 14).civil.contains("коллежский регистратор") && row(before, 14).military.contains("корнет"))
        #expect(row(before, 6).navy.contains("капитан 1-го ранга"))
        #expect(!row(before, 5).military.contains("бригадир"), "бригадира упразднили в 1796 году")

        let after = RankLadder.make(dictionary: dictionary, year: 1900)
        #expect(row(after, 8).military.contains("капитан") && !row(after, 8).military.contains("майор"))
        #expect(row(after, 12).military.contains("корнет") && row(after, 10).military.contains("поручик"))
        #expect(row(after, 10).navy.contains("мичман"))

        let catherine = RankLadder.make(dictionary: dictionary, year: 1780)
        #expect(row(catherine, 5).military.contains("бригадир"))

        #expect(before.address(forClass: 1) == "ваше высокопревосходительство")
        #expect(before.address(forClass: 3) == "ваше превосходительство")
        #expect(before.address(forClass: 5) == "ваше высокородие")
        #expect(before.address(forClass: 7) == "ваше высокоблагородие")
        #expect(before.address(forClass: 12) == "ваше благородие")
        #expect(RankLadder.roman(14) == "XIV" && RankLadder.roman(9) == "IX" && RankLadder.roman(4) == "IV")
    }

    @Test("Кто кого старше: чины персонажей — только из прочитанного")
    func attribution() throws {
        let matcher = try Self.matcher()
        let first = "Майор Ковалёв ходил по Невскому. Капитан Тушин стоял у пушек. Там был и поручик Пирогов. Ковалёв, майор, раскланялся."
        let second = "Через год Тушин, полковник артиллерии, вспоминал об этом."
        let names = ["Ковалёв", "Тушин", "Пирогов"].map {
            NameIndex.Entry(name: $0, stem: BookSearch.stem($0), count: 5, firstSpine: 0, firstOffset: 0)
        }
        let read = RankAttribution.persons(chapters: [(0, first)], names: names, matcher: matcher, year: 1842)
        #expect(read.map(\.name) == ["Ковалёв", "Тушин", "Пирогов"])
        #expect(read.map(\.rankTitle) == ["майор", "капитан", "поручик"])
        #expect(read.first?.mentions == 2, "«майор Ковалёв» и «Ковалёв, майор»")
        let order = RankAttribution.compare(read, toClass: 9)
        #expect(order.senior.map(\.name) == ["Ковалёв"] && order.equal.map(\.name) == ["Тушин"] && order.junior.map(\.name) == ["Пирогов"])

        // Дальше места чтения — производство Тушина ещё не видно.
        #expect(!read.contains { $0.rankTitle == "полковник" })
        let all = RankAttribution.persons(chapters: [(0, first), (1, second)], names: names, matcher: matcher, year: 1842)
        #expect(all.first { $0.name == "Тушин" }?.rankTitle == "полковник", "поровну упоминаний — старший чин")
    }

    // MARK: - Предложение и настройки

    @Test("Предложение: книга по-русски, написана до 1931 года, классика или автор-классик")
    func suggestion() {
        #expect(RealiaSuggestion.isLikely(language: "ru", year: 1842, tags: [], authors: []))
        #expect(RealiaSuggestion.isLikely(language: "ru-RU", year: 1930, tags: [], authors: []))
        #expect(!RealiaSuggestion.isLikely(language: "ru", year: 2015, tags: [], authors: []))
        #expect(RealiaSuggestion.isLikely(language: "ru", year: nil, tags: ["Русская классика"], authors: []))
        #expect(RealiaSuggestion.isLikely(language: "ru", year: nil, tags: [], authors: ["Лев Николаевич Толстой"]))
        #expect(!RealiaSuggestion.isLikely(language: "en", year: 1850, tags: ["Classics"], authors: []))
        #expect(!RealiaSuggestion.isLikely(language: nil, year: 1850, tags: [], authors: []))
    }

    @Test("Настройки: включение у книги, плотность и скрытые слова — общие")
    func settings() throws {
        let defaults = try #require(UserDefaults(suiteName: "realia-\(UUID().uuidString)"))
        let book = UUID()
        let other = UUID()
        #expect(RealiaSettings.load(book: book, defaults: defaults) == RealiaSettings())
        var settings = RealiaSettings.load(book: book, defaults: defaults)
        settings.enabled = true
        settings.density = 3
        settings.hidden = ["бричка"]
        settings.save(book: book, defaults: defaults)
        #expect(RealiaSettings.load(book: book, defaults: defaults) == settings)
        let neighbour = RealiaSettings.load(book: other, defaults: defaults)
        #expect(neighbour.enabled == nil && neighbour.density == 3 && neighbour.hidden == ["бричка"])
    }

    // MARK: - Контроллер

    @MainActor
    @Test("Контроллер: размечает главу после включения, точки ложатся на слова вёрстки, «скрыть» убирает")
    func controller() async throws {
        let defaults = try #require(UserDefaults(suiteName: "realia-\(UUID().uuidString)"))
        let text = "Подъехала бричка. Ямщик слез с козел, а бричка осталась."
        let typeset = Self.typeset(text)
        let controller = RealiaController(bookID: UUID(), language: "ru", year: 1842, defaults: defaults,
                                          lemmatizer: StubLemmatizer())
        controller.chapterText = { _ in text }
        #expect(controller.shouldSuggest && !controller.isActive)
        controller.chapterShown(0)
        #expect(controller.marks(forSpine: 0).isEmpty, "выключен — ничего не ищем")
        controller.setEnabled(true)
        for _ in 0..<200 where controller.marks(forSpine: 0).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.marks(forSpine: 0).map(\.entryID) == ["бричка", "ямщик"], "бричка — один раз")
        controller.setDensity(1)
        #expect(controller.marks(forSpine: 0).map(\.entryID) == ["бричка"], "ямщик — полузнакомое слово")
        controller.setDensity(2)

        let highlights = controller.highlights(in: typeset, range: NSRange(location: 0, length: typeset.length), color: CGColor(gray: 0, alpha: 1))
        #expect(highlights.count == 2 && highlights.allSatisfy { $0.style == .dotted })
        let brichka = try #require(highlights.first)
        #expect((typeset.attributed.string as NSString).substring(with: brichka.range) == "бричка")
        let hit = try #require(controller.mark(atTypesetIndex: brichka.range.location + 2, in: typeset))
        controller.open(hit)
        #expect(controller.card?.entry.id == "бричка")
        controller.hide("бричка")
        #expect(controller.card == nil && controller.marks(forSpine: 0).map(\.entryID) == ["ямщик"])
        controller.unhideAll()
        #expect(controller.marks(forSpine: 0).count == 2)
        #expect(!controller.shouldSuggest, "читатель уже решил")
    }

    @MainActor
    @Test("«Объяснить реалию»: слово словаря — карточка; без модели — понятное сообщение")
    func explanation() throws {
        let controller = RealiaController(bookID: UUID(), language: "ru", year: 1842,
                                          defaults: try #require(UserDefaults(suiteName: "realia-\(UUID().uuidString)")),
                                          lemmatizer: StubLemmatizer())
        controller.explain(word: "бричку", context: "Он сел в бричку.")
        #expect(controller.card?.entry.id == "бричка" && controller.explanation == nil)
        controller.availability = { .appleIntelligenceNotEnabled }
        controller.explain(word: "фортепьяно", context: "Играли на фортепьяно.")
        #expect(controller.explanation?.state == .unavailable(RecapAvailability.appleIntelligenceNotEnabled.message))
        let request = RealiaPrompts.explain(word: "фортепьяно", context: "Играли на фортепьяно.", year: 1842)
        #expect(request.kind == .answer && request.prompt.contains("фортепьяно") && request.instructions.contains("1842"))
    }

    // MARK: - Отрисовка

    static let column = CGSize(width: 320, height: 520)

    static func typeset(_ text: String) -> TypesetChapter {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(text)]),
        ])
        return AttributedBuilder(settings: ReaderSettings(hyphenation: false)).build(.init(
            node: node, spineIndex: 0, columnWidth: column.width, columnHeight: column.height, bookLanguage: "ru"
        ))
    }

    @Test("Отрисовка: точки — только под словом; глифы и остальная страница не меняются")
    func dottedUnderline() throws {
        let chapter = Self.typeset("Подъехала рессорная бричка, и все вышли на крыльцо посмотреть, кто приехал в город.")
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let word = (chapter.attributed.string as NSString).range(of: "бричка")
        let rect = try #require(layout.rects(for: word).first)
        // Полоса точек — с ряд пикселей над краем строки: верх точки задевает этот ряд,
        // и там, где у буквы светлый край сглаживания, пиксель темнеет от точки.
        let band = CGRect(x: rect.minX - 1, y: rect.minY - 3, width: rect.width + 2, height: 4)

        func render(_ highlights: [PageHighlight]) -> (inBand: Int, elsewhere: Int) {
            let context = CGContext(data: nil, width: Int(Self.column.width), height: Int(Self.column.height), bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: Self.column))
            PageRenderer().draw(layout: layout, chapter: chapter, in: context, theme: .light, images: [:], highlights: highlights)
            let image = context.makeImage()!
            let data = CFDataGetBytePtr(image.dataProvider!.data)!
            var inBand = 0
            var elsewhere = 0
            for y in 0..<image.height {
                for x in 0..<image.width where data[(image.height - 1 - y) * image.bytesPerRow + x * 4] < 200 {
                    let point = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
                    if band.contains(point) { inBand += 1 } else { elsewhere += 1 }
                }
            }
            return (inBand, elsewhere)
        }
        let without = render([])
        let with = render([PageHighlight(range: word, color: CGColor(gray: 0, alpha: 1), style: .dotted)])
        #expect(with.inBand > without.inBand + 10, "точки нарисованы")
        #expect(with.elsewhere == without.elsewhere, "остальная страница не изменилась")
    }
}
