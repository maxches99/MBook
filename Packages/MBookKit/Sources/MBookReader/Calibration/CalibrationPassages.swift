import Foundation

/// Вопрос на понимание: три варианта, один верный.
public struct CalibrationQuestion: Codable, Hashable, Sendable {
    public var text: String
    public var options: [String]
    public var correct: Int

    public init(text: String, options: [String], correct: Int) {
        self.text = text
        self.options = options
        self.correct = correct
    }

    public var isWellFormed: Bool {
        !text.isEmpty && options.count >= 2 && options.indices.contains(correct)
            && Set(options.map { $0.lowercased() }).count == options.count
    }
}

/// Отрывок для калибровки: встроенный (с вопросами, заложенными вручную) или из книги,
/// которую читают сейчас (вопросы — от модели на устройстве, если она есть).
public struct CalibrationPassage: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var language: String
    /// «Чехов, «Дама с собачкой»» — подпись под отрывком.
    public var source: String
    public var text: String
    public var questions: [CalibrationQuestion]

    public init(id: String, language: String, source: String, text: String, questions: [CalibrationQuestion]) {
        self.id = id
        self.language = language
        self.source = source
        self.text = text
        self.questions = questions
    }

    public var characters: Int { text.count }
}

/// Встроенные отрывки — начала произведений общественного достояния, на русском и
/// английском, по 300–600 знаков: 20–35 секунд чтения. Вопросы — о том, что прямо
/// сказано в отрывке, а не о книге: прочитавший отвечает, пробежавший глазами — нет.
/// Тексты — по общедоступным изданиям, в современной орфографии.
public enum CalibrationLibrary {
    public static func passages(language: String) -> [CalibrationPassage] {
        language == "ru" ? russian : english
    }

    /// Язык встроенных текстов по языку интерфейса: русский или английский.
    public static func defaultLanguage(preferred: [String]) -> String {
        preferred.first.map { RecapLanguages.code($0) } == "ru" ? "ru" : "en"
    }

    private static func q(_ text: String, _ options: [String], _ correct: Int) -> CalibrationQuestion {
        CalibrationQuestion(text: text, options: options, correct: correct)
    }

    static let russian: [CalibrationPassage] = [
        CalibrationPassage(
            id: "ru-karenina", language: "ru", source: "Л. Толстой, «Анна Каренина»",
            text: "Все счастливые семьи похожи друг на друга, каждая несчастливая семья несчастлива по-своему. Всё смешалось в доме Облонских. Жена узнала, что муж был в связи с бывшею в их доме француженкою-гувернанткой, и объявила мужу, что не может жить с ним в одном доме. Положение это продолжалось уже третий день и мучительно чувствовалось и самими супругами, и всеми членами семьи, и домочадцами.",
            questions: [
                q("В чьём доме всё смешалось?", ["У Облонских", "У Карениных", "У Щербацких"], 0),
                q("Сколько дней продолжалось положение?", ["Неделю", "Третий день", "Месяц"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-dama", language: "ru", source: "А. Чехов, «Дама с собачкой»",
            text: "Говорили, что на набережной появилось новое лицо: дама с собачкой. Дмитрий Дмитрич Гуров, проживший в Ялте уже две недели и привыкший тут, тоже стал интересоваться новыми лицами. Сидя в павильоне у Верне, он видел, как по набережной прошла молодая дама, невысокого роста блондинка, в берете; за нею бежал белый шпиц.",
            questions: [
                q("Сколько Гуров прожил в Ялте?", ["Две недели", "Два месяца", "Три дня"], 0),
                q("Какая собака бежала за дамой?", ["Чёрный пудель", "Рыжая такса", "Белый шпиц"], 2),
            ]
        ),
        CalibrationPassage(
            id: "ru-dochka", language: "ru", source: "А. Пушкин, «Капитанская дочка»",
            text: "Отец мой Андрей Петрович Гринёв в молодости своей служил при графе Минихе и вышел в отставку премьер-майором в 17.. году. С тех пор жил он в своей Симбирской деревне, где и женился на девице Авдотье Васильевне Ю., дочери бедного тамошнего дворянина. Нас было девять человек детей. Все мои братья и сёстры умерли во младенчестве.",
            questions: [
                q("Где жил отец рассказчика после отставки?", ["В Москве", "В Симбирской деревне", "В Оренбурге"], 1),
                q("Сколько было детей в семье?", ["Девять", "Трое", "Пятеро"], 0),
            ]
        ),
        CalibrationPassage(
            id: "ru-mumu", language: "ru", source: "И. Тургенев, «Муму»",
            text: "В одной из отдалённых улиц Москвы, в сером доме с белыми колоннами, антресолью и покривившимся балконом, жила некогда барыня, вдова, окружённая многочисленною дворней. Сыновья её служили в Петербурге, дочери вышли замуж; она выезжала редко и уединённо доживала последние годы своей скупой и скучающей старости.",
            questions: [
                q("Какого цвета был дом барыни?", ["Жёлтый", "Серый", "Белый"], 1),
                q("Где служили её сыновья?", ["В Петербурге", "В Москве", "В армии на Кавказе"], 0),
            ]
        ),
        CalibrationPassage(
            id: "ru-bela", language: "ru", source: "М. Лермонтов, «Герой нашего времени»",
            text: "Я ехал на перекладных из Тифлиса. Вся поклажа моей тележки состояла из одного небольшого чемодана, который до половины был набит путевыми записками о Грузии. Большая часть из них, к счастию для вас, потеряна, а чемодан с остальными вещами, к счастию для меня, остался цел.",
            questions: [
                q("Откуда ехал рассказчик?", ["Из Тифлиса", "Из Москвы", "Из Пятигорска"], 0),
                q("Что случилось с большей частью записок?", ["Их украли", "Они потеряны", "Их сжёг автор"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-tolsty", language: "ru", source: "А. Чехов, «Толстый и тонкий»",
            text: "На вокзале Николаевской железной дороги встретились два приятеля: один толстый, другой тонкий. Толстый только что пообедал на вокзале, и губы его, подёрнутые маслом, лоснились, как спелые вишни. Пахло от него хересом и флёр-д'оранжем. Тонкий же только что вышел из вагона и был навьючен чемоданами, узлами и картонками. Пахло от него ветчиной и кофейной гущей.",
            questions: [
                q("Где встретились приятели?", ["На вокзале", "В трактире", "На пароходе"], 0),
                q("Чем пахло от тонкого?", ["Хересом", "Табаком", "Ветчиной и кофейной гущей"], 2),
            ]
        ),
        CalibrationPassage(
            id: "ru-dushi", language: "ru", source: "Н. Гоголь, «Мёртвые души»",
            text: "В ворота гостиницы губернского города NN въехала довольно красивая рессорная небольшая бричка, в какой ездят холостяки: отставные подполковники, штабс-капитаны, помещики, имеющие около сотни душ крестьян, — словом, все те, которых называют господами средней руки. В бричке сидел господин, не красавец, но и не дурной наружности, ни слишком толст, ни слишком тонок.",
            questions: [
                q("Куда въехала бричка?", ["В ворота гостиницы", "В усадьбу помещика", "На почтовую станцию"], 0),
                q("Каким был господин в бричке?", ["Очень толстым", "Ни толст, ни тонок", "Красавцем"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-chinovnik", language: "ru", source: "А. Чехов, «Смерть чиновника»",
            text: "В один прекрасный вечер не менее прекрасный экзекутор, Иван Дмитрич Червяков, сидел во втором ряду кресел и глядел в бинокль на «Корневильские колокола». Он глядел и чувствовал себя на верху блаженства. Но вдруг лицо его поморщилось, глаза подкатились, дыхание остановилось… он отвёл от глаз бинокль, нагнулся и… апчхи!!! Чихнул, как видите.",
            questions: [
                q("В каком ряду сидел Червяков?", ["В первом", "Во втором", "На галёрке"], 1),
                q("Что случилось с Червяковым?", ["Он уснул", "Он уронил бинокль", "Он чихнул"], 2),
            ]
        ),
        CalibrationPassage(
            id: "ru-kashtanka", language: "ru", source: "А. Чехов, «Каштанка»",
            text: "Молодая рыжая собака — помесь такса с дворняжкой — очень похожая мордой на лисицу, бегала взад и вперёд по тротуару и беспокойно оглядывалась по сторонам. Изредка она останавливалась и, плача, приподнимая то одну озябшую лапу, то другую, старалась дать себе отчёт: как это могло случиться, что она заблудилась?",
            questions: [
                q("На кого была похожа мордой собака?", ["На лисицу", "На волка", "На кошку"], 0),
                q("Что случилось с собакой?", ["Её прогнали", "Она заблудилась", "Она поранила лапу"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-nos", language: "ru", source: "Н. Гоголь, «Нос»",
            text: "Марта 25 числа случилось в Петербурге необыкновенно странное происшествие. Цирюльник Иван Яковлевич, живущий на Вознесенском проспекте (фамилия его утрачена, и даже на вывеске его — где изображён господин с запачканною щекою и надписью: «И кровь отворяют» — не выставлено ничего более), цирюльник Иван Яковлевич проснулся довольно рано и услышал запах горячего хлеба.",
            questions: [
                q("Кем был Иван Яковлевич?", ["Булочником", "Цирюльником", "Чиновником"], 1),
                q("Какой запах он услышал, проснувшись?", ["Горячего хлеба", "Кофе", "Дыма"], 0),
            ]
        ),
        CalibrationPassage(
            id: "ru-smotritel", language: "ru", source: "А. Пушкин, «Станционный смотритель»",
            text: "Кто не проклинал станционных смотрителей, кто с ними не бранивался? Кто, в минуту гнева, не требовал от них роковой книги, дабы вписать в оную свою бесполезную жалобу на притеснение, грубость и неисправность? Кто не почитает их извергами человеческого рода, равными покойным подьячим или по крайней мере муромским разбойникам?",
            questions: [
                q("Что требуют у смотрителей в гневе?", ["Лошадей", "Книгу для жалоб", "Денег назад"], 1),
                q("С кем сравнивают смотрителей?", ["С разбойниками", "С купцами", "С солдатами"], 0),
            ]
        ),
        CalibrationPassage(
            id: "ru-shinel", language: "ru", source: "Н. Гоголь, «Шинель»",
            text: "В департаменте… но лучше не называть, в каком департаменте. Ничего нет сердитее всякого рода департаментов, полков, канцелярий и, словом, всякого рода должностных сословий. Теперь уже всякий частный человек считает в лице своём оскорблённым всё общество. Итак, во избежание всяких неприятностей, лучше департамент, о котором идёт дело, мы назовём одним департаментом.",
            questions: [
                q("Почему рассказчик не называет департамент?", ["Он забыл название", "Во избежание неприятностей", "Департамент закрыт"], 1),
                q("Как в итоге назван департамент?", ["Одним департаментом", "Главным департаментом", "Никак"], 0),
            ]
        ),
        CalibrationPassage(
            id: "ru-pikovaya", language: "ru", source: "А. Пушкин, «Пиковая дама»",
            text: "Однажды играли в карты у конногвардейца Нарумова. Долгая зимняя ночь прошла незаметно; сели ужинать в пятом часу утра. Те, которые остались в выигрыше, ели с большим аппетитом; прочие, в рассеянности, сидели перед пустыми своими приборами. Но шампанское явилось, разговор оживился, и все приняли в нём участие.",
            questions: [
                q("У кого играли в карты?", ["У Нарумова", "У Германна", "У графини"], 0),
                q("Когда сели ужинать?", ["В полночь", "В пятом часу утра", "В восемь вечера"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-bulba", language: "ru", source: "Н. Гоголь, «Тарас Бульба»",
            text: "— А поворотись-ка, сын! Экой ты смешной какой! Что это на вас за поповские подрясники? И эдак все ходят в академии? — Такими словами встретил старый Бульба двух сыновей своих, учившихся в киевской бурсе и приехавших уже на дом к отцу.",
            questions: [
                q("Сколько сыновей встретил Бульба?", ["Одного", "Двух", "Троих"], 1),
                q("Где учились сыновья?", ["В киевской бурсе", "В Петербурге", "В Варшаве"], 0),
            ]
        ),
        CalibrationPassage(
            id: "ru-otcy", language: "ru", source: "И. Тургенев, «Отцы и дети»",
            text: "— Что, Пётр? не видать ещё? — спрашивал 20 мая 1859 года, выходя без шапки на низкое крылечко постоялого двора на *** шоссе, барин лет сорока с небольшим, в запылённом пальто и клетчатых панталонах, у своего слуги, молодого и щекастого малого с беловатым пухом на подбородке и маленькими тусклыми глазёнками.",
            questions: [
                q("Как звали слугу?", ["Пётр", "Иван", "Аркадий"], 0),
                q("Сколько лет было барину?", ["Лет двадцать", "Сорок с небольшим", "Около шестидесяти"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-hameleon", language: "ru", source: "А. Чехов, «Хамелеон»",
            text: "Через базарную площадь идёт полицейский надзиратель Очумелов в новой шинели и с узелком в руке. За ним шагает рыжий городовой с решетом, доверху наполненным конфискованным крыжовником. Кругом тишина… На площади ни души… Открытые двери лавок и кабаков глядят на свет божий уныло, как голодные пасти; около них нет даже нищих.",
            questions: [
                q("Что нёс городовой?", ["Конфискованный крыжовник", "Арбузы", "Собаку"], 0),
                q("Кто был на площади?", ["Толпа торговцев", "Ни души", "Нищие"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-detstvo", language: "ru", source: "Л. Толстой, «Детство»",
            text: "12 августа 18.., ровно в третий день после дня моего рождения, в который мне минуло десять лет и в который я получил такие чудесные подарки, в семь часов утра Карл Иваныч разбудил меня, ударив над самой моей головой хлопушкой — из сахарной бумаги на палке — по мухе.",
            questions: [
                q("Сколько лет исполнилось рассказчику?", ["Десять", "Семь", "Двенадцать"], 0),
                q("Чем Карл Иваныч ударил по мухе?", ["Книгой", "Хлопушкой", "Полотенцем"], 1),
            ]
        ),
        CalibrationPassage(
            id: "ru-oblomov", language: "ru", source: "И. Гончаров, «Обломов»",
            text: "В Гороховой улице, в одном из больших домов, народонаселения которого стало бы на целый уездный город, лежал утром в постели, на своей квартире, Илья Ильич Обломов. Это был человек лет тридцати двух-трёх от роду, среднего роста, приятной наружности, с тёмно-серыми глазами, но с отсутствием всякой определённой идеи в чертах лица.",
            questions: [
                q("На какой улице жил Обломов?", ["На Гороховой", "На Невском", "На Садовой"], 0),
                q("Сколько ему было лет?", ["Около двадцати", "Тридцать два-три", "Пятьдесят"], 1),
            ]
        ),
    ]

    static let english: [CalibrationPassage] = [
        CalibrationPassage(
            id: "en-pride", language: "en", source: "Jane Austen, Pride and Prejudice",
            text: "It is a truth universally acknowledged, that a single man in possession of a good fortune, must be in want of a wife. However little known the feelings or views of such a man may be on his first entering a neighbourhood, this truth is so well fixed in the minds of the surrounding families, that he is considered the rightful property of some one or other of their daughters.",
            questions: [
                q("What must a single man with a good fortune want?", ["A house", "A wife", "A friend"], 1),
                q("Whose property is he considered?", ["The town's", "His mother's", "Some daughter's of the neighbours"], 2),
            ]
        ),
        CalibrationPassage(
            id: "en-carol", language: "en", source: "Charles Dickens, A Christmas Carol",
            text: "Marley was dead: to begin with. There is no doubt whatever about that. The register of his burial was signed by the clergyman, the clerk, the undertaker, and the chief mourner. Scrooge signed it: and Scrooge's name was good upon 'Change, for anything he chose to put his hand to. Old Marley was as dead as a door-nail.",
            questions: [
                q("Who was dead?", ["Marley", "Scrooge", "The clerk"], 0),
                q("What is Marley compared to?", ["A stone", "A door-nail", "A candle"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-moby", language: "en", source: "Herman Melville, Moby-Dick",
            text: "Call me Ishmael. Some years ago—never mind how long precisely—having little or no money in my purse, and nothing particular to interest me on shore, I thought I would sail about a little and see the watery part of the world. It is a way I have of driving off the spleen and regulating the circulation.",
            questions: [
                q("How much money did the narrator have?", ["Little or none", "A fortune", "Just enough for a ship"], 0),
                q("What did he decide to do?", ["Go home", "Sail about a little", "Find work on shore"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-holmes", language: "en", source: "Arthur Conan Doyle, A Scandal in Bohemia",
            text: "To Sherlock Holmes she is always the woman. I have seldom heard him mention her under any other name. In his eyes she eclipses and predominates the whole of her sex. It was not that he felt any emotion akin to love for Irene Adler. All emotions, and that one particularly, were abhorrent to his cold, precise but admirably balanced mind.",
            questions: [
                q("What is she always to Holmes?", ["The client", "The woman", "The enemy"], 1),
                q("Did Holmes love Irene Adler?", ["Yes, deeply", "He never met her", "No, emotions were abhorrent to him"], 2),
            ]
        ),
        CalibrationPassage(
            id: "en-alice", language: "en", source: "Lewis Carroll, Alice's Adventures in Wonderland",
            text: "Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do: once or twice she had peeped into the book her sister was reading, but it had no pictures or conversations in it, \"and what is the use of a book,\" thought Alice, \"without pictures or conversations?\"",
            questions: [
                q("Where was Alice sitting?", ["By her sister on the bank", "In the garden", "In a library"], 0),
                q("What did the sister's book lack?", ["A cover", "Pictures and conversations", "An ending"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-time", language: "en", source: "H. G. Wells, The Time Machine",
            text: "The Time Traveller (for so it will be convenient to speak of him) was expounding a recondite matter to us. His grey eyes shone and twinkled, and his usually pale face was flushed and animated. The fire burned brightly, and the soft radiance of the incandescent lights in the lilies of silver caught the bubbles that flashed and passed in our glasses.",
            questions: [
                q("What colour were the Time Traveller's eyes?", ["Blue", "Brown", "Grey"], 2),
                q("What was burning brightly?", ["The fire", "A candle", "The lamp outside"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-treasure", language: "en", source: "Robert Louis Stevenson, Treasure Island",
            text: "Squire Trelawney, Dr. Livesey, and the rest of these gentlemen having asked me to write down the whole particulars about Treasure Island, from the beginning to the end, keeping nothing back but the bearings of the island, and that only because there is still treasure not yet lifted, I take up my pen and go back to the time when my father kept the Admiral Benbow inn.",
            questions: [
                q("What does the narrator keep back?", ["The bearings of the island", "The names of the pirates", "The size of the treasure"], 0),
                q("What did his father keep?", ["A shop", "The Admiral Benbow inn", "A ship"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-pip", language: "en", source: "Charles Dickens, Great Expectations",
            text: "My father's family name being Pirrip, and my Christian name Philip, my infant tongue could make of both names nothing longer or more explicit than Pip. So, I called myself Pip, and came to be called Pip. I give Pirrip as my father's family name, on the authority of his tombstone and my sister.",
            questions: [
                q("What was the narrator's Christian name?", ["Pirrip", "Philip", "Peter"], 1),
                q("On whose authority does he give the family name?", ["His tombstone and his sister", "His uncle", "A church register"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-boat", language: "en", source: "Jerome K. Jerome, Three Men in a Boat",
            text: "There were four of us—George, and William Samuel Harris, and myself, and Montmorency. We were sitting in my room, smoking, and talking about how bad we were—bad from a medical point of view I mean, of course. We were all feeling seedy, and we were getting quite nervous about it.",
            questions: [
                q("How many of them were there?", ["Three", "Four", "Five"], 1),
                q("In what sense were they 'bad'?", ["Medically", "Morally", "At rowing"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-dorian", language: "en", source: "Oscar Wilde, The Picture of Dorian Gray",
            text: "The studio was filled with the rich odour of roses, and when the light summer wind stirred amidst the trees of the garden, there came through the open door the heavy scent of the lilac, or the more delicate perfume of the pink-flowering thorn.",
            questions: [
                q("What filled the studio?", ["The smell of paint", "The odour of roses", "Tobacco smoke"], 1),
                q("What season is it?", ["Summer", "Winter", "Autumn"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-buck", language: "en", source: "Jack London, The Call of the Wild",
            text: "Buck did not read the newspapers, or he would have known that trouble was brewing, not alone for himself, but for every tide-water dog, strong of muscle and with warm, long hair, from Puget Sound to San Diego. Because men, groping in the Arctic darkness, had found a yellow metal, thousands of men were rushing into the Northland.",
            questions: [
                q("What had men found in the Arctic?", ["Oil", "A yellow metal", "A lost ship"], 1),
                q("Which dogs were in trouble?", ["Strong ones with warm, long hair", "Small house dogs", "Only Buck"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-tom", language: "en", source: "Mark Twain, The Adventures of Tom Sawyer",
            text: "\"Tom!\" No answer. \"Tom!\" No answer. \"What's gone with that boy, I wonder? You TOM!\" No answer. The old lady pulled her spectacles down and looked over them about the room; then she put them up and looked out under them. She seldom or never looked through them for so small a thing as a boy.",
            questions: [
                q("Who is calling Tom?", ["His teacher", "An old lady", "His friend"], 1),
                q("Did she look through her spectacles?", ["Seldom or never, for a boy", "Yes, always", "She had none"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-emma", language: "en", source: "Jane Austen, Emma",
            text: "Emma Woodhouse, handsome, clever, and rich, with a comfortable home and happy disposition, seemed to unite some of the best blessings of existence; and had lived nearly twenty-one years in the world with very little to distress or vex her. She was the youngest of the two daughters of a most affectionate, indulgent father.",
            questions: [
                q("How long had Emma lived in the world?", ["Nearly twenty-one years", "Thirty years", "Sixteen years"], 0),
                q("Which daughter was she?", ["The eldest", "The youngest of two", "The only one"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-jekyll", language: "en", source: "Robert Louis Stevenson, Strange Case of Dr Jekyll and Mr Hyde",
            text: "Mr. Utterson the lawyer was a man of a rugged countenance that was never lighted by a smile; cold, scanty and embarrassed in discourse; backward in sentiment; lean, long, dusty, dreary and yet somehow lovable.",
            questions: [
                q("What was Mr. Utterson's profession?", ["Doctor", "Lawyer", "Banker"], 1),
                q("Was his face often lighted by a smile?", ["Never", "Always", "Only at dinner"], 0),
            ]
        ),
        CalibrationPassage(
            id: "en-worlds", language: "en", source: "H. G. Wells, The War of the Worlds",
            text: "No one would have believed in the last years of the nineteenth century that this world was being watched keenly and closely by intelligences greater than man's and yet as mortal as his own; that as men busied themselves about their various concerns they were scrutinised and studied, perhaps almost as narrowly as a man with a microscope might scrutinise the transient creatures that swarm and multiply in a drop of water.",
            questions: [
                q("When is this happening?", ["The last years of the nineteenth century", "The Middle Ages", "The year 2000"], 0),
                q("What are men compared to?", ["Stars in the sky", "Creatures in a drop of water", "Ants on a hill"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-eyre", language: "en", source: "Charlotte Brontë, Jane Eyre",
            text: "There was no possibility of taking a walk that day. We had been wandering, indeed, in the leafless shrubbery an hour in the morning; but since dinner the cold winter wind had brought with it clouds so sombre, and a rain so penetrating, that further out-door exercise was now out of the question.",
            questions: [
                q("Why was a walk impossible?", ["Cold wind and rain", "Illness", "It was night"], 0),
                q("When had they wandered in the shrubbery?", ["Never", "An hour in the morning", "All afternoon"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-huck", language: "en", source: "Mark Twain, Adventures of Huckleberry Finn",
            text: "You don't know about me without you have read a book by the name of The Adventures of Tom Sawyer; but that ain't no matter. That book was made by Mr. Mark Twain, and he told the truth, mainly. There was things which he stretched, but mainly he told the truth.",
            questions: [
                q("Who made the book about Tom Sawyer?", ["Mr. Mark Twain", "Tom himself", "Aunt Polly"], 0),
                q("Did he tell the truth?", ["Never", "Mainly", "Word for word"], 1),
            ]
        ),
        CalibrationPassage(
            id: "en-mole", language: "en", source: "Kenneth Grahame, The Wind in the Willows",
            text: "The Mole had been working very hard all the morning, spring-cleaning his little home. First with brooms, then with dusters; then on ladders and steps and chairs, with a brush and a pail of whitewash; till he had dust in his throat and eyes, and splashes of whitewash all over his black fur, and an aching back and weary arms.",
            questions: [
                q("What was the Mole doing?", ["Spring-cleaning his home", "Digging a tunnel", "Cooking dinner"], 0),
                q("What colour was his fur?", ["Brown", "Black", "Grey"], 1),
            ]
        ),
    ]
}
