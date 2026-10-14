# Архитектура

## 1. Карта модулей

Проект — Xcode workspace с локальным Swift-пакетом. Логика живёт в модулях, приложение —
тонкая оболочка. Это даёт быстрые юнит-тесты без симулятора и возможность отлаживать
парсеры и пагинатор из командной строки (`swift test`).

```
MBook.xcodeproj              приложение (App target, ресурсы, Info.plist, entitlements)
Watch/                       приложение для часов и виджеты циферблата: снимок с iPhone и пульт через
                             WatchConnectivity; связаны только с продуктом MBookWatchLink (ADR-093)
QuickLook/                   расширения Quick Look iOS и Mac: обложки и предпросмотр книг в «Файлах»
                             и Finder; связаны только с продуктом MBookGlance (ADR-070)
Packages/MBookKit/           локальный SPM-пакет
  ├── MBookDomain            модель предметной области, без зависимостей
  ├── MBookFormatEPUB        парсер EPUB 2/3  → MBookDomain
  ├── MBookFormatFB2         парсер FB2 / FB2.ZIP → MBookDomain
  ├── MBookFormats           TXT, HTML, RTF, DOCX, ODT, MOBI, комиксы, PDF, DjVu; «взгляд» на книгу
  │                          (BookGlancer: сведения и обложка без открытия, ADR-070)
  │                          PDF своей вёрсткой и «Исправить текст» — производный слой (ADR-109)
  ├── MBookTypeset           вёрстка: дерево → NSAttributedString → страницы
  ├── MBookLibrary           хранилище: SQLite (GRDB), файлы, импорт
  ├── MBookOPDS              клиент OPDS 1.2 / 2.0
  ├── MBookTransfer          передача по Wi-Fi: свой HTTP-сервер на Network.framework
  ├── MBookOCR               текст на сканах PDF и DjVu: Vision на устройстве, очередь, кэш по хешу и странице
  ├── MBookWatchLink         часы ↔ iPhone: снимок, команды пульта, подписи; без зависимостей, есть watchOS
  ├── MBookDictionary        офлайн-словари StarDict и Lingvo DSL: свой индекс на диске, dictzip (ADR-086)
  ├── MBookSharedUI          SwiftUI-экраны iOS и macOS: каталоги, загрузки, статистика
  └── MBookUI                вьюхи читалки (UIKit) и общие SwiftUI-компоненты
```

Направление зависимостей строго вниз:

```
App → MBookUI → MBookTypeset → MBookDomain
App → MBookLibrary → { MBookFormatEPUB, MBookFormatFB2 } → MBookDomain
App → MBookOPDS → MBookDomain
```

`MBookDomain` не знает ни про UIKit, ни про файловую систему. `MBookTypeset` знает про
CoreText, но не про хранилище. Парсеры не знают про вёрстку.

## 2. Ключевая идея: одно промежуточное дерево

EPUB — это XHTML с CSS. FB2 — это свой XML без CSS. Если тащить их различия дальше парсера,
получится два движка и двойной набор багов. Поэтому оба формата сводятся к одному
нормализованному дереву, и всё, что ниже, работает только с ним.

```swift
// MBookDomain

public indirect enum DocumentNode: Sendable {
    case text(String)
    case block(BlockKind, attrs: NodeAttributes, children: [DocumentNode])
    case inline(InlineKind, children: [DocumentNode])
    case image(ResourceRef, alt: String?, intrinsicSize: CGSize?)
    case rule                       // <hr>, <empty-line> как разделитель секций
    case math(MathFormula)          // MathML: поддерево разметки + TeX/линейный текст (ADR-073)
}

public enum BlockKind: Sendable {
    case paragraph
    case heading(level: Int)        // 1...6
    case blockquote
    case epigraph                   // FB2 <epigraph>, EPUB .epigraph
    case poem                       // контейнер строф
    case verse                      // строка стиха: не переносится, не выравнивается по ширине
    case list(ordered: Bool)
    case listItem
    case codeBlock
    case figure                     // изображение с подписью
    case section(id: String?)       // узел оглавления
}

public enum InlineKind: Sendable {
    case emphasis, strong, strikethrough, code, subscriptText, superscriptText
    case link(target: LinkTarget)
    case footnote(id: String)       // сноска: раскрывается поповером, не уводит со страницы
}

public struct NodeAttributes: Sendable {
    public var id: String?          // якорь для навигации и восстановления позиции
    public var style: ComputedStyle // уже разрешённый стиль, без каскада
    public var lang: String?        // влияет на переносы
}
```

Важно: **CSS-каскад разрешается в парсере EPUB**, а не в движке вёрстки. На выход
парсер отдаёт `ComputedStyle` — плоскую структуру уже вычисленных значений
(шрифт, начертание, выравнивание, отступы, красная строка). FB2-парсер заполняет её
из фиксированной таблицы соответствий. Движок вёрстки не знает слова «CSS».

```swift
public struct ComputedStyle: Sendable, Hashable {
    public var fontScale: Double = 1.0        // относительно базового кегля читалки
    public var weight: FontWeight = .regular
    public var italic: Bool = false
    public var alignment: TextAlignment = .inherited
    public var firstLineIndent: Double?       // в em
    public var spaceBefore: Double = 0        // в em
    public var spaceAfter: Double = 0
    public var marginLeading: Double = 0
    public var marginTrailing: Double = 0
    public var monospaced: Bool = false
    public var keepWithNext: Bool = false     // заголовок не отрывается от абзаца
}
```

Пользовательские настройки типографики (шрифт, кегль, интерлиньяж, поля) **перекрывают**
книжные: книжный стиль задаёт относительные величины, читалка — абсолютные. Отдельный
тумблер «уважать оформление книги» отключает применение `ComputedStyle` из EPUB целиком,
оставляя только структуру. Это спасает от книг с кошмарной вёрсткой.

## 3. Протокол документа

```swift
public protocol BookDocument: Sendable {
    var metadata: BookMetadata { get }
    var spine: [SpineItem] { get }              // линейный порядок чтения
    var toc: [TOCEntry] { get }                 // дерево оглавления, ссылается в spine
    var footnotes: [String: DocumentNode] { get } // id → содержимое сноски

    func content(of item: SpineItem) async throws -> DocumentNode
    func resource(_ ref: ResourceRef) async throws -> Data
}

public struct SpineItem: Sendable, Identifiable {
    public let id: String
    public let index: Int
    public let characterCount: Int   // заполняется при индексации, нужен для прогресса
}
```

`content(of:)` ленивый: главу парсим при первом обращении и кладём в LRU-кэш на
несколько глав. Разворачивать всю книгу в память нельзя — «Война и мир» в FB2 это
~3 млн символов, дерево узлов на неё съест сотни мегабайт.

## 4. Движок вёрстки

Самая рискованная часть проекта. Разбираю подробно.

### 4.1 Почему CoreText, а не TextKit 2

TextKit 2 отлично решает задачу «длинный скроллящийся текст с ленивой вёрсткой viewport'а».
Постраничная разбивка в нём делается неочевидно: придётся ходить по
`NSTextLayoutFragment` и резать вручную, а API для вопроса «какой диапазон текста влез
в прямоугольник» там нет.

У CoreText такой API есть и он прямой:

```swift
let framesetter = CTFramesetterCreateWithAttributedString(attributed)
let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: start, length: 0), path, nil)
let visible = CTFrameGetVisibleStringRange(frame)   // ровно то, что влезло
let next = start + visible.length                   // начало следующей страницы
```

Один вызов на страницу, точный результат, полностью детерминирован. Поэтому:

- **пагинация** — CoreText (`CTFramesetter`);
- **отрисовка страницы** — тот же `CTFrame`, рисуем в `CGContext` внутри `UIView.draw(_:)`
  или в `CALayer`;
- **TextKit 2** остаётся вариантом для вертикального скролла (режим «лента» вместо страниц),
  если он появится в v2. Домен и стилизация у них общие, отличается только последний шаг.

### 4.2 Конвейер

```
DocumentNode
   ↓ StyleResolver      применяет настройки читалки поверх ComputedStyle
   ↓ AttributedBuilder  → NSAttributedString + [BlockBreak] + [Attachment]
   ↓ Paginator          → [PageBox]  (CTFramesetter, по одной главе за раз)
   ↓ PageRenderer       → CTFrame, отрисовка в контекст
```

`AttributedBuilder` попутно строит:
- **карту якорей** `[String: Int]` — id элемента → смещение в строке главы,
  для перехода по оглавлению и ссылкам;
- **карту вложений** — изображения как `NSTextAttachment` с уже посчитанным размером
  (вписан в ширину колонки, с сохранением пропорций; если высота > 0.8 страницы,
  картинка выносится на отдельную страницу принудительным разрывом);
- **обратную карту** смещение → узел, для поиска, выделений и сносок.

### 4.3 Что такое страница

```swift
public struct PageBox: Sendable, Hashable {
    public let spineIndex: Int
    public let range: NSRange        // диапазон в NSAttributedString главы
    public let pageInChapter: Int
    public let contentHeight: CGFloat
}
```

Страница — не картинка и не текст, а **диапазон**. Отрисовка всегда выводится из диапазона
заново. Это значит, что смена шрифта не ломает состояние: пересчитали диапазоны, нашли
страницу, содержащую текущий якорь, показали её.

### 4.4 Разрывы, которые CoreText не сделает сам

`CTFrameGetVisibleStringRange` режет по строкам, но не знает про смысл. Поверх него нужен
слой правил:

- заголовок не остаётся последней строкой на странице (`keepWithNext`);
- висячие строки: не оставлять одну строку абзаца в начале/конце страницы
  (минимум 2 сверху, 2 снизу; если абзац из одной строки — исключение);
- изображение не разрывается — либо влезает целиком, либо уезжает на следующую страницу;
- стихотворная строфа не разрывается, если её высота меньше страницы;
- явный разрыв (`page-break-before: always`, начало новой секции FB2 при
  включённой настройке «главы с новой страницы»).

Реализация: пагинатор получает от `AttributedBuilder` массив `BlockBreak` — позиций границ
блоков с флагами «нельзя резать внутри», «нельзя отрывать от следующего». После того как
CoreText вернул сырой разрыв, разрыв сдвигается назад до ближайшей допустимой позиции.
Есть предохранитель: если сдвиг назад съедает больше 35% страницы, разрыв оставляем сырым —
иначе на книге с одним гигантским неразрывным блоком получим пустые страницы.

### 4.5 Переносы

Русский текст без переносов при выравнивании по ширине выглядит плохо — дыры между словами.
`NSParagraphStyle.hyphenationFactor` работает, но управляется грубо. Даём в настройках
переключатель и используем системный словарь:

```swift
CFStringGetHyphenationLocationBeforeIndex(string, index, range, 0, locale, nil)
```

Локаль берём из `NodeAttributes.lang`, с откатом на язык книги из метаданных, затем на
`ru_RU`. Проверить наличие словаря заранее: `CFStringIsHyphenationAvailableForLocale`.

### 4.6 Производительность и кэш пагинации

Считать все страницы книги при открытии нельзя: у толстого романа это десятки секунд.
Схема:

1. При открытии верстается **только текущая глава** — читатель видит страницу мгновенно.
2. Соседние главы (±1) верстаются фоново, чтобы листание через границу главы не лагало.
3. Остальные главы верстаются фоновой задачей с низким приоритетом, результат пишется
   в кэш. До её завершения общее число страниц неизвестно — показываем прогресс в
   процентах по символам, а «стр. N из M» появляется после индексации.
4. Кэш ключуется хешем от `(bookID, layoutSignature)`, где сигнатура — это шрифт, кегль,
   интерлиньяж, поля, ширина/высота колонки, переносы, выравнивание, версия движка.
   Смена любой настройки — новый ключ, старый вытесняется по LRU.

Хранение кэша: отдельная таблица SQLite `pagination_cache(book_id, signature, spine_index, pages BLOB)`,
где `pages` — компактно упакованный массив диапазонов. Кэш считается расходным: потеря
означает только повторный расчёт.

Вёрстка идёт на выделенном акторе. `CTFramesetter` можно использовать с разных потоков,
но объекты создаются дорого — держим по одному фреймсеттеру на главу, переиспользуем.

Бюджеты, которые считаем нарушением:
- открытие книги до первой страницы: **< 400 мс** (FB2 3 МБ, iPhone 12);
- листание страницы: **< 16 мс** (страница уже сверстана, рисуем из `CTFrame`);
- полная индексация книги в фоне: **< 20 с**, не греет телефон, прерывается при уходе в фон;
- пиковая память на книге 5 МБ: **< 150 МБ**;
- полка на 3000 книг после запуска: **< 100 МБ**, процессорное время первых 40 с — **< 5 с**
  (ADR-068: 56–63 МБ и 3,3 с; обложки — уменьшенные копии в кэше с потолком 48 МБ, а не
  оригиналы всей полки);
- книга-файл на сотни мегабайт (PDF, CBZ, EPUB): память после открытия **не растёт с размером
  файла** — файл отображается, страницы комикса читаются из архива по одной; CBR/CB7/CBT —
  не больше 16 МБ распакованного в памяти, остальное во временной папке;
- Spotlight на запуске и в фоне: работа пропорциональна изменениям, а не размеру полки;
- у кэшей полки и вёрстки — потолок по стоимости и слив по `MemoryPressure` (предупреждение о памяти,
  уход в фон);
- комикс лентой (вебтун): раскодированы только страницы на экране и рядом, ушедшая с экрана
  отпускает картинку; общий кэш раскодированных страниц комиксов — не больше 160 МБ (ADR-076);
  при приближении ленты страница на экране раскодируется подробнее, но не больше 48 МБ.

Замер — `make bench` на «Войне и мире» (ADR-061): таблица против этих бюджетов. Память и запуск
на больших файлах и полке — `mbook-dump --perf-synth|--perf-open|--perf-shelf|--perf-archive`
(ADR-068).

## 5. Позиция чтения

Страница — величина плавающая: сменил кегль, и «страница 143» ничего не значит. Поэтому
сохраняется не страница, а якорь:

```swift
public struct ReadingLocator: Codable, Hashable, Sendable {
    public let spineIndex: Int
    public let characterOffset: Int    // смещение в нормализованном тексте главы
    public let elementID: String?      // ближайший предшествующий id, если есть
    public let progression: Double     // 0...1 по всей книге — только для UI
}
```

`characterOffset` считается по тексту главы после нормализации, а не по исходному XML —
иначе изменение парсера сдвинет все сохранённые позиции. Нормализация фиксируется как
контракт: схлопывание пробелов, `\r\n → \n`, NFC-нормализация Unicode, неразрывные пробелы
сохраняются. Версия нормализатора пишется рядом с локатором; при её смене позиции
пересчитываются по `elementID`, а если и его нет — оставляем как есть и отмечаем как
приблизительную.

`progression` считается через накопленные `characterCount` по spine. Это честная оценка
«сколько текста прочитано», в отличие от «страниц», которые зависят от настроек.

## 6. Модель данных

SQLite через **GRDB**, не SwiftData. Причины: предсказуемые миграции, нормальный доступ
из фоновых задач, FTS5 для полнотекстового поиска, возможность руками посмотреть базу.
SwiftData в 2024–2025 ещё ловил сюрпризы на фоновых контекстах, а библиотека на несколько
тысяч книг — не тот случай, где хочется сюрпризов.

```sql
CREATE TABLE book (
    id            TEXT PRIMARY KEY,          -- UUID
    title         TEXT NOT NULL,
    sort_title    TEXT NOT NULL,             -- для сортировки: без артиклей, lowercase
    series        TEXT,
    series_index  REAL,
    language      TEXT,
    format        TEXT NOT NULL,             -- 'epub' | 'fb2'
    file_path     TEXT NOT NULL,             -- относительно Application Support/Books
    file_size     INTEGER NOT NULL,
    content_hash  TEXT NOT NULL,             -- SHA-256, для дедупликации при импорте
    cover_path    TEXT,
    char_count    INTEGER,                   -- NULL пока не проиндексирована
    added_at      REAL NOT NULL,
    opened_at     REAL,
    source        TEXT,                      -- 'import' | 'opds:<catalog_id>'
    is_drm        INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE author (id TEXT PRIMARY KEY, name TEXT NOT NULL, sort_name TEXT NOT NULL);
CREATE TABLE book_author (book_id TEXT, author_id TEXT, role TEXT, ord INTEGER,
    PRIMARY KEY (book_id, author_id, role));

CREATE TABLE reading_state (
    book_id       TEXT PRIMARY KEY REFERENCES book(id) ON DELETE CASCADE,
    spine_index   INTEGER NOT NULL,
    char_offset   INTEGER NOT NULL,
    element_id    TEXT,
    progression   REAL NOT NULL,
    normalizer_v  INTEGER NOT NULL,
    updated_at    REAL NOT NULL,
    finished_at   REAL
);

CREATE TABLE bookmark (
    id TEXT PRIMARY KEY, book_id TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
    spine_index INTEGER, char_offset INTEGER, element_id TEXT,
    preview TEXT,                              -- первые ~120 символов, для списка
    note TEXT, created_at REAL NOT NULL
);

CREATE TABLE highlight (
    id TEXT PRIMARY KEY, book_id TEXT NOT NULL REFERENCES book(id) ON DELETE CASCADE,
    spine_index INTEGER NOT NULL,
    start_offset INTEGER NOT NULL, end_offset INTEGER NOT NULL,
    text TEXT NOT NULL,                        -- копия, чтобы цитата пережила смену парсера
    color INTEGER NOT NULL, note TEXT, created_at REAL NOT NULL
);

CREATE TABLE collection (id TEXT PRIMARY KEY, name TEXT NOT NULL, ord INTEGER NOT NULL);
CREATE TABLE collection_book (collection_id TEXT, book_id TEXT, ord INTEGER,
    PRIMARY KEY (collection_id, book_id));

CREATE TABLE opds_catalog (
    id TEXT PRIMARY KEY, title TEXT NOT NULL, url TEXT NOT NULL,
    auth_kind TEXT,                            -- NULL | 'basic'; сам секрет — в Keychain
    keychain_ref TEXT, added_at REAL NOT NULL, last_used_at REAL
);

CREATE VIRTUAL TABLE book_fts USING fts5(
    title, authors, series, annotation, content=''    -- поиск по библиотеке
);
```

Поиск **внутри** книги в базе не индексируется: главы парсятся на лету и ищутся линейно
по нормализованному тексту. На книге в 3 млн символов это десятки миллисекунд — индекс
не окупает сложность инвалидации.

## 7. Файловое хранилище

```
Application Support/
  Books/<book-uuid>/
      original.epub | original.fb2 | original.fb2.zip   -- исходник as-is, не трогаем
      unpacked/                                          -- только для EPUB, распакованный ZIP
      cover.jpg
  library.sqlite
Caches/
  pagination/                                            -- расходный, система может чистить
```

Исходный файл сохраняется без изменений — это позволяет переиндексировать книгу при
исправлении парсера и отдать файл наружу через «Поделиться».

EPUB распаковывается целиком при импорте, а не читается из ZIP по требованию: внутри книги
ресурсы дёргаются постоянно (шрифты, картинки, CSS), и держать ZIP открытым ради этого
хуже, чем потратить место. FB2 — один файл, распаковка не нужна; FB2.ZIP распаковывается
в `original.fb2`.

Все каталоги книг помечаются `isExcludedFromBackup = false` (книги в бэкапе нужны),
`Caches/pagination` — по определению вне бэкапа.

## 8. Слой приложения

SwiftUI для всего, кроме самой страницы книги.

```
MBookApp
 └── LibraryScene          NavigationSplitView: сайдбар (коллекции, каталоги) + сетка книг
      ├── BookGridView     обложки, контекстное меню, поиск, сортировка
      ├── BookDetailSheet  метаданные, прогресс, действия
      ├── ReaderScene      полноэкранная читалка
      │    ├── PageHostView        UIViewControllerRepresentable
      │    │    └── ReaderPageController   UIKit: жесты, листание, выделение
      │    ├── ReaderChromeView    верхняя/нижняя панель, слайдер прогресса
      │    ├── TOCView             оглавление + закладки + цитаты (три вкладки)
      │    └── TypographyView      настройки шрифта, темы, полей
      └── OPDSScene        браузер каталога, поиск, очередь загрузок
```

Читалка — UIKit, потому что нужны: точный контроль жестов (тап по зонам, свайп, длинное
нажатие для выделения), кастомное меню выделения, анимация листания и рендеринг в
`CGContext`. Заворачивать это в SwiftUI — бороться с фреймворком.

Состояние: `@Observable`-классы, один `ReaderViewModel` на открытую книгу, вся вёрстка —
за actor'ом `TypesetService`. Никаких синглтонов, зависимости передаются через
инициализатор.

### Листание

Три режима, настройка пользователя:
- **сдвиг** (по умолчанию) — страница уезжает вбок, самый быстрый и предсказуемый;
- **без анимации** — мгновенная замена, для людей, которых раздражает движение;
- **скролл** — вертикальная лента вместо страниц (v2, когда появится TextKit 2 путь).

Реализация листания: два-три слоя `CALayer` с уже отрисованными соседними страницами,
переключение — сдвиг transform'а. Отрисовка соседей идёт заранее, в момент показа
текущей страницы.

## 9. iPadOS

Не «то же самое, но крупнее»:

- **Разворот в две колонки** при ширине > 700 pt в альбомной ориентации. Пагинатор в этом
  режиме получает колонку вдвое уже; одна «страница» UI = две колонки текста.
- **Multi-window**: `UIWindowSceneDelegate`, каждая сцена держит свою книгу. Две книги
  рядом — сценарий, ради которого iPad вообще берут.
- **Клавиатура**: стрелки и пробел — листание, `⌘F` — поиск, `⌘T` — оглавление,
  `Esc` — выход из читалки. Через `UIKeyCommand`.
- **Указатель**: `UIPointerInteraction` на зонах листания.
- **Stage Manager / Slide Over**: макет пересчитывается по `traitCollection`, а не по
  ориентации устройства.

## 10. Доступность

Даже для проекта «для себя» это дёшево сделать сразу и дорого прикрутить потом:

- **Dynamic Type** — кегль читалки задаётся в пунктах пользователем, но весь UI-хром
  (панели, оглавление, настройки) масштабируется системно через `.font(.body)` и
  `UIFontMetrics`.
- **VoiceOver** на странице книги: текст страницы отдаётся как один
  `UIAccessibilityElement` с `accessibilityLabel` = текст диапазона; листание —
  `accessibilityScroll`. Это даёт работающее озвучивание без text-to-speech движка.
- **Уменьшение движения** — `UIAccessibility.isReduceMotionEnabled` отключает анимацию
  листания.
- Контраст тем проверяется на 4.5:1 для основного текста.

## 11. Тестирование

| Слой | Чем проверяем |
|---|---|
| Парсеры | Swift Testing, корпус реальных книг в `Tests/Fixtures`, снапшоты дерева в JSON |
| Пагинатор | Детерминированные тесты: фиксированный шрифт → ожидаемые диапазоны страниц |
| Свойства | Сумма диапазонов страниц == длина главы, без дыр и пересечений; повторный прогон даёт тот же результат |
| Локаторы | round-trip: позиция → смена кегля → позиция указывает на тот же текст |
| БД | Миграции прогоняются на снапшотах старых схем |
| UI | Снапшот-тесты ключевых экранов, вручную |

Отдельно — **корпус проблемных книг**. Заводится с первого дня: каждый раз, когда книга
сломала парсер или вёрстку, файл (или его урезанная копия) кладётся в фикстуры вместе
с тестом. Через полгода это самый ценный актив проекта.

## 12. Риски

| Риск | Вероятность | Что делаем |
|---|---|---|
| Кривой EPUB в дикой природе (битый XML, неверные пути, отсутствующий NCX) | Высокая | Парсер везде терпимый: не падаем, а деградируем. Битая глава → страница с сообщением, остальная книга читается |
| Производительность пагинации на толстых книгах | Средняя | Ленивая вёрстка по главам + фоновый индекс + кэш. Бюджеты зафиксированы в §4.6, проверяются на «Войне и мире» с первого этапа |
| Кодировки FB2 (windows-1251 без BOM, битая декларация) | Высокая | Явное определение кодировки, эвристика по частотам кириллицы как откат |
| Объём работы по CSS-подмножеству | Средняя | Подмножество зафиксировано в FORMATS.md. Всё, что вне его, игнорируется молча. Тумблер «игнорировать оформление книги» как страховка |
| Выделения текста поверх CoreText | Средняя | Собственный слой: hit-test через `CTLineGetStringIndexForPosition`, рисование прямоугольников из `CTLineGetTypographicBounds`. Работы на несколько дней, не на неделю |
| OPDS-каталоги отвечают невалидным Atom | Средняя | Терпимый парсер, явное сообщение об ошибке с возможностью посмотреть сырой ответ |
