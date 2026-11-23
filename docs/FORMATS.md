# Форматы: что парсим и где грабли

## 1. EPUB

### 1.1 Что это физически

ZIP-архив с обязательной структурой:

```
mimetype                    первым в архиве, без сжатия, содержимое "application/epub+zip"
META-INF/container.xml      указывает путь к OPF
META-INF/encryption.xml     есть → DRM или обфускация шрифтов
OEBPS/content.opf           метаданные, манифест, spine
OEBPS/toc.ncx               оглавление EPUB 2
OEBPS/nav.xhtml             оглавление EPUB 3
OEBPS/*.xhtml               главы
OEBPS/*.css, *.jpg, *.ttf   ресурсы
```

Пути внутри произвольные — `OEBPS` это соглашение, а не требование. Единственная надёжная
точка входа: `META-INF/container.xml` → `rootfiles/rootfile/@full-path`.

### 1.2 Порядок разбора

1. Открыть ZIP, прочитать `container.xml`, получить путь к OPF.
2. Разобрать OPF:
   - `<metadata>` — Dublin Core: `dc:title`, `dc:creator` (с `opf:role` и `opf:file-as`),
     `dc:language`, `dc:identifier`, `dc:date`, `dc:publisher`, `dc:description`.
     В EPUB 3 то же может лежать в `<meta refines="#id" property="...">` — поддержать оба.
     Авторы — создатели с ролью `aut` или без роли (`opf:role` или `refines` + `role`):
     переводчик, художник, редактор в авторы не идут; если иначе авторов нет — все
     создатели. HTML в `dc:description` (разметкой или экранированный, как пишет Calibre)
     становится текстом по абзацам.
   - `<manifest>` — id → href + media-type. Обложка: `<meta name="cover" content="id">`
     (EPUB 2) или `properties="cover-image"` (EPUB 3), иначе картинка с `cover` в имени —
     самая короткая по пути, одна и та же при каждом открытии.
   - `<spine>` — порядок чтения: HTML и SVG-страницы (иллюстрация, титул), остальное
     пропускается. `linear="no"` (обложка, примечания, колофон) остаётся в spine на своём
     месте с `SpineItem.isLinear = false` — номера глав не сдвигаются, позиции, закладки и
     выделения у открытых книг на месте. Читалка при чтении подряд (листание, автолистание,
     быстрое чтение) такую главу пропускает; новая книга открывается с первой главы
     основного потока. Открытая по ссылке или из оглавления — листается к соседям: так
     дочитывают примечания из нескольких файлов. Книги-макеты листаются по spine как есть.
3. Оглавление: EPUB 3 — `nav.xhtml` с `epub:type="toc"` (`ol` или `ul`); EPUB 2 — `toc.ncx`,
   путь из `spine/@toc`, иначе по типу `application/x-dtbncx+xml` в манифесте. Пункт без
   своей главы в spine — `<span>` без ссылки или ссылка на титул части вне spine — раздел:
   ведёт на первую вложенную главу, без вложенных пропадает, без названия уступает место
   своим пунктам. Нет ни nav, ни NCX — оглавление из заголовков `h1`–`h3` в главах.
4. Главы парсятся лениво, по одной.

### 1.3 Подмножество HTML

Поддерживаем: `p, div, span, h1..h6, em, i, strong, b, u, s, strike, del, ins, sub, sup,
br, hr, blockquote, cite, q, a, img, image, svg>image, ul, ol, li, dl, dt, dd, pre, code,
section, article, aside, figure, figcaption, table, tr, td, th`, а также формулы MathML
`math` (с префиксом `m:` и без) — см. §1.6.

Таблицы в v1 рендерятся упрощённо — как последовательность строк с разделителями,
без выравнивания колонок. Настоящая табличная вёрстка поверх CoreText это отдельный
большой кусок работы; отложено.

Выбрасываем вместе с содержимым: `script, style` (CSS из `<head>` собирается отдельно),
`template, video, audio, canvas, iframe, noembed, noframes` — внутри них код или запасной
текст для браузера («Ваш браузер не поддерживает видео»). Скрытое разметкой — атрибут
`hidden`, `display: none` в инлайновом `style` или в CSS книги — тоже не текст; `id` такого
элемента остаётся якорем. Всё прочее, чего нет в списке выше, — **содержимое неизвестного
тега обрабатываем**, как если бы это был `div`. Иначе на нестандартной вёрстке потеряется текст.

Частные случаи, где текст иначе пропадал или слипался:

- `dl` — `dt` жирным абзацем, `dd` абзацем с отступом слева;
- `<caption>` — абзацем над таблицей; абзацы внутри ячейки — через перевод строки;
- вложенный `ul`/`ol` без своего `li` достаётся предыдущему пункту, текст прямо в
  списке — отдельным пунктом;
- `ruby` — чтение в скобках после знака: `<rp>` книги или свои скобки;
- `svg` без картинки внутри — надписи `<text>` текстом; так же разбирается SVG-страница
  в spine;
- именованные сущности — весь набор HTML 4 (`&alpha;`, `&eacute;`, `&minus;`…),
  незнакомая остаётся как есть.

### 1.4 Подмножество CSS

Селекторы (разбор — `CSSSelector` из MBookXML): тип (`p`), `*`, класс (`.epigraph`),
id (`#x`), атрибуты (`[lang="en"]`), `:not(…)`, потомок (`div p`), ребёнок (`blockquote > p`),
группировка (`h1, h2`); непонятный селектор в группе (`a:hover`, `::before`, `epub|type`)
выпадает один, остальные работают. Соседи (`+`, `~`) и номер среди них (`:first-child`,
`:nth-child`) игнорируем: глава разбирается по ходу, соседей справа ещё нет. Предки
элемента ведутся цепочкой со счётчиками тегов, `id` и классов — правило, которому нужен
предок, какого нет, отсеивается без обхода цепочки. Специфичность — как в CSS: `id`
сотни, классы, атрибуты и псевдоклассы десятки, теги единицы; при равной — порядок.

Свойства, которые применяем (и в таблице книги, и в инлайновом `style` любого элемента,
включая `span`; `!important` не мешает, но и не повышает приоритет):

```
font-style, font-weight, font-size (em/rem/%/pt/px/ключевые слова), font-family,
  font-variant (капитель), text-align, text-indent, margin, margin-top/bottom/left/right
  (em/rem/%/pt/px), text-decoration (underline, line-through — рисует вёрстка),
  text-transform (uppercase, lowercase, capitalize — меняется сам текст, длина не
  меняется: «ß» не становится «SS»), page-break-after/break-after: avoid, display: none,
  vertical-align (только sub/super, у инлайнов — индексом)
```

Теги `u` и `ins` — подчёркивание, `s`, `del`, `strike` — зачёркивание.

`font-size` у инлайна (`<span style="font-size: 0.8em">`, класс) — кегль фрагмента
относительно окружающего текста, в пределах 0,7–1,8. У индексов, ссылок-сносок и буквицы
свой размер — кегль книги им не добавляется. Как и кегль блока, работает только с
оформлением книги; во всплывающей сноске подчёркивание и зачёркивание тоже видны.

Всё остальное — `float`, `position`, `flex`, `grid`, `width` в пикселях, цвета фона,
`line-height` из книги — игнорируется. Цвет текста и фона задаёт тема читалки, а не книга:
иначе на тёмной теме получим чёрный текст на чёрном.

`font-size` в пикселях конвертируется в относительный через деление на 16 — книжные
абсолютные кегли ломают настройки читателя.

### 1.5 Грабли

| Проблема | Что делать |
|---|---|
| Битый XHTML (незакрытые теги, `&nbsp;` без DTD) | Парсер должен быть терпимым. `XMLParser` строгий — падает. Нужен либо предварительный «ремонт» (замена именованных сущностей, автозакрытие), либо свой толерантный токенизатор. Планирую свой: строгий парсер на дикой библиотеке нежизнеспособен |
| Относительные пути `../Images/x.jpg`, URL-энкодинг в href | Нормализовать пути относительно файла главы, декодировать percent-encoding |
| Обфусцированные шрифты (IDPF / Adobe font mangling) | Первые 1040 (Adobe) или 1024 (IDPF) байт зашифрованы XOR по ключу из `dc:identifier`. Расшифровать при распаковке, иначе шрифт не загрузится |
| Настоящий DRM (Adobe ADEPT, Readium LCP) | Детектим по `META-INF/encryption.xml` с незнакомым алгоритмом или `META-INF/license.lcpl`. Помечаем книгу `is_drm`, показываем честное сообщение. Не пытаемся обойти |
| Fixed-layout (`rendition:layout="pre-paginated"`) | Детектим по OPF-метаданным. Страница — в WebKit через свою схему `mbook-fxl://` (`FixedLayoutSchemeHandler`): файлы из архива, ответ несёт Content-Security-Policy — картинки, стили и шрифты только из книги и `data:`, скрипты и запросы запрещены; cookies и кэш не сохраняются, переход по ссылке наружу отменяется |
| Ссылки между главами `chapter3.xhtml#note5` | Резолвим в `(spineIndex, elementID)`. Ссылка на внешний http — открываем в Safari с подтверждением |
| Сноски EPUB 3: `epub:type="noteref"` → `epub:type="footnote"` | Содержимое цели вытаскиваем в `footnotes`, показываем поповером. Целевой блок при этом исключается из основного потока — кроме файла примечаний: если вне сносок в главе нет текста, кроме заголовков, сноски остаются в потоке, иначе глава из оглавления открылась бы пустой |
| Сноски EPUB 2 без семантики | Эвристика: ссылка на якорь в пределах книги, текст ссылки — маркер сноски: до трёх цифр, `[1]`, `(2)`, `*`, `†` → сноска. Голая цифра — сноска, если ссылка не в `sup` и якорь не похож на страницу или главу (`page_12`, `chapter1`, `ch2`, `toc`…): «стр. <a>12</a>» — переход. «1812», «гл. 2» — не маркеры |
| `mimetype` не первый / сжат | Формально невалидно. Всё равно открываем — таких книг в дикой природе много |
| Книга в архиве с директорией верхнего уровня | Нет `META-INF/container.xml` в корне — ищем его ровно на один уровень глубже; папка с ним одна — она и корень книги (`ZIPArchive.epubRoot`), пути `container.xml` считаются от неё. Две и больше — это архив с несколькими книгами, не EPUB |
| Одна глава дважды в spine | Повтор отбрасываем: путь главы — её идентификатор, повтор ронял открытие |
| Главы не в UTF-8 | Порядок: BOM, UTF-16 без BOM по нулям через байт, объявленная кодировка (`<?xml encoding>`, `<meta charset>`, `@charset` в CSS), UTF-8; байты не UTF-8 и в windows-1251 из них кириллица — windows-1251 (`MarkupText.decode`). Так читаются все XML, XHTML и CSS книги |

### 1.6 Формулы MathML

`<math>` (префикс пространства имён `m:` снимается разбором XML) становится узлом
`DocumentNode.math` с поддеревом презентационной разметки (ADR-073). `display="block"`
(или старое `mode="display"`) — отдельный абзац по центру, иначе формула стоит в строке
на её базовой линии.

| Что | Как |
|---|---|
| Токены `mi`, `mn`, `mo`, `mtext`, `ms`, `mspace` | `mi` из одной буквы — курсив, длиннее (`sin`) — прямо; `mo` `-` → `−`; `mathvariant` — математическими алфавитами Unicode |
| `mrow`, `mstyle`, `mpadded`, `mphantom`, `merror`, `maction`, `semantics` | группа; `mstyle` меняет `mathvariant`, `scriptlevel`, `displaystyle`, `mathsize`; `mphantom` занимает место, но не рисуется |
| `msub`, `msup`, `msubsup` | индексы кеглем 0,71, подъём от высоты основания |
| `mfrac` | дробь на оси; в строке — индексным кеглем; `linethickness` (0 — без черты) |
| `msqrt`, `mroot` | знак корня линиями во всю высоту подкоренного |
| `munder`, `mover`, `munderover` | суммы, интегралы, `lim`: в выключной формуле — над и под знаком, в строке — индексами; `accent` — над основанием, черта и стрелка — во всю ширину |
| `mfenced`, скобки в `mrow` | растягиваются по высоте содержимого строки (`stretchy="false"` — нет) |
| `mtable`, `mtr`, `mlabeledtr`, `mtd` | простая сетка, середина на оси, `columnalign`; метка `mlabeledtr` пропускается |
| `menclose` | `box`, `top`, `bottom`, `left`, `right`, зачёркивания, `radical` |
| `annotation`, `annotation-xml` | не рисуются; `annotation encoding="application/x-tex"` — текст формулы |
| Остальное (`mmultiscripts`, `mglyph`…) | линейная запись содержимого — не пустота и не падение |

Текст формулы для поиска, копирования, чтения вслух и выделения — TeX из аннотации или
`alttext`, иначе линейная запись: `(a+b)/2`, `x^2`, `√(x+1)`, `∑_(i = 1)^n`. Цвета из
`mathcolor` не берём — формула рисуется цветом темы.

### 1.7 Озвучка (Media Overlays)

EPUB 3 может нести свой звук: у главы в манифесте `media-overlay="id"` — ссылка на SMIL,
в SMIL — пары «кусок текста ↔ отрезок звука» (ADR-078):

```xml
<seq epub:textref="../text/ch1.xhtml" epub:type="chapter">
  <par><text src="../text/ch1.xhtml#s1"/><audio src="../audio/ch1.mp3" clipBegin="0:00:01.2" clipEnd="3.5s"/></par>
</seq>
```

| Что | Как |
|---|---|
| `media-overlay` у `<item>` главы | spine → путь SMIL; есть хоть один — книга «с озвучкой», значок на полке |
| `<par>` | фраза: глава по пути `text src`, `id` после `#` (без `#` — вся глава); `audio src` относительно SMIL |
| Вложенные `<seq>`, `epub:textref` | раскрываются в порядке документа; своего звука у `seq` нет |
| `<par>` без `<audio>` или без `<text>` | пропускается |
| `clipBegin` / `clipEnd` | время SMIL: `1:02:03.5`, `02:03.5`, `12.3s`, `500ms`, `1.5min`, `2h`, просто `12.3`, `npt=12.3s`; нет `clipBegin` — 0; нет `clipEnd` — до конца файла |
| `media:active-class` | запоминаем, но подсвечиваем своей подложкой (как чтение вслух), CSS книги не трогаем |
| `media:duration` | общий — для сведения; длина дорожки берётся из SMIL (самый поздний конец фразы) |
| `media:narrator`, `media:playback-active-class` | не используем |

Фраза встаёт в текст по якорю: `id` элементов разбор XHTML сохраняет (`NodeAttributes.id`
у блоков, пустой `.anchor` у инлайнов), вёрстка собирает `TypesetChapter.anchors`. Конец
фразы — начало следующей фразы той же главы, но не дальше конца абзаца. Фраза назад по
тексту или по времени (врезка, прочитанная позже; повтор файла) выбрасывается — карта
требует, чтобы и текст, и звук шли вперёд. Звук играет AVPlayer, которому нужен файл:
аудиофайл главы извлекается из ZIP потоком во временную папку, книга целиком не
распаковывается. Книги-макеты (фиксированная вёрстка, детские книжки с картинками)
открываются в WebKit — там озвучки пока нет.

## 2. FB2

### 2.1 Что это

Один XML-файл, либо он же внутри ZIP (`.fb2.zip`, обычно одна книга в архиве).

```xml
<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"
             xmlns:l="http://www.w3.org/1999/xlink">
  <description>
    <title-info>
      <genre>sf</genre>
      <author><first-name/><middle-name/><last-name/></author>
      <book-title/><annotation/><date/><coverpage><image l:href="#cover.jpg"/></coverpage>
      <lang/><sequence name="Цикл" number="2"/>
    </title-info>
    <document-info/><publish-info/>
  </description>
  <body>
    <section><title><p>Глава 1</p></title><p>Текст…</p></section>
  </body>
  <body name="notes"><section id="n1"><title><p>1</p></title><p>Сноска</p></section></body>
  <binary id="cover.jpg" content-type="image/jpeg">base64…</binary>
</FictionBook>
```

### 2.2 Отображение в домен

| FB2 | DocumentNode |
|---|---|
| `section` | `.block(.section(id:))` — узел оглавления |
| `title` | `.block(.heading(level:))`, level = глубина вложенности section |
| `subtitle` | `.block(.heading(level: depth+1))` |
| `p` | `.block(.paragraph)` |
| `empty-line` | `.rule` без линии — вертикальный пропуск |
| `epigraph` | `.block(.epigraph)` |
| `cite` | `.block(.blockquote)` |
| `poem` / `stanza` / `v` | `.block(.poem)` → `.block(.verse)` |
| `emphasis` | `.inline(.emphasis)` |
| `strong` | `.inline(.strong)` |
| `strikethrough`, `sub`, `sup`, `code` | соответствующие `.inline` |
| `a` с `type="note"` | `.inline(.footnote(id:))` |
| `a` прочие | `.inline(.link(...))` |
| `image` | `.image(ResourceRef(binaryID))` |
| `binary` | ресурс: base64 → `Data`, отдаётся по id |
| `body name="notes"` | не в spine; секции разбираются в `footnotes` по id |

Spine у FB2 нет как такового — разбиваем на «главы» по `section` верхнего уровня внутри
основного `body`. Секция больше 50 тыс. знаков с вложенными секциями режется на них
(рекурсивно, заголовок и эпиграф до первой вложенной — своя глава); без вложенных и больше
100 тыс. — по абзацам на куски около 50 тыс. Иначе том романа — одна глава, и ленивая
загрузка теряет смысл (ADR-061). Тело без секций целиком пока одна глава.

### 2.3 Грабли

| Проблема | Что делать |
|---|---|
| **Кодировки.** Половина русских FB2 в `windows-1251` | Читать первые 1024 байта как ASCII, выдрать `encoding="…"` из XML-декларации, перекодировать весь файл в UTF-8 перед парсингом. Если декларации нет: BOM → UTF-8/UTF-16; иначе эвристика по частоте байтов 0xC0–0xFF (кириллица в cp1251) против валидности UTF-8 |
| Декларация врёт (написано UTF-8, лежит cp1251) | Если декодирование как UTF-8 даёт ошибку — откатываемся на cp1251 молча |
| `binary` огромные (обложка в 5 МБ base64) | Не декодировать все `binary` при открытии. Парсить в два прохода: первый собирает только позиции `binary` в файле, декодирование — по требованию |
| Вложенные `section` глубиной 5+ | Оглавление строится рекурсивно, уровень заголовка ограничиваем 6 |
| `<p>` внутри `<title>` | Несколько `p` в title = многострочный заголовок, склеиваем через перенос строки, а не через пробел |
| Пробелы и переводы строк внутри `<p>` | Схлопывать по правилам XML-нормализации, но сохранять неразрывные пробелы (`\u{00A0}`) |
| Файл целиком в память | FB2 на 10 МБ в память положить можно, а вот дерево узлов на всю книгу — нет. Поэтому: файл в память, дерево — по главам |
| `.fb2.zip` с несколькими файлами внутри | Берём первый `*.fb2`; если их несколько — импортируем как несколько книг |

## 3. OPDS

### 3.1 Что поддерживаем

- **OPDS 1.2** (Atom XML) — основной, это то, на чём работает подавляющее большинство
  каталогов, включая Calibre Content Server;
- **OPDS 2.0** (JSON) — определяем по `Content-Type: application/opds+json`, поддержать
  вторым приоритетом.

### 3.2 Типы фидов

- **Navigation feed** — список ссылок-разделов. `<link type="application/atom+xml;profile=opds-catalog;kind=navigation">`
- **Acquisition feed** — список книг. Каждая `<entry>` — книга с метаданными и
  ссылками на скачивание.

Различаем по `Content-Type` ссылки и по наличию `acquisition`-ссылок в записях.

### 3.3 Что достаём из entry

```
title, author/name, summary или content, dcterms:issued, dc:language,
category/@label (жанры), link rel="http://opds-spec.org/image" (обложка),
link rel="http://opds-spec.org/image/thumbnail" (миниатюра),
link rel="http://opds-spec.org/acquisition" + type (ссылка на файл)
```

Ссылки скачивания фильтруем по `type`: берём `application/epub+zip`,
`application/fb2+zip`, `application/x-fictionbook+xml`, `application/fb2+xml`.
Если для книги доступны оба формата — показываем выбор, по умолчанию EPUB.
Варианты `.../acquisition/buy`, `/borrow`, `/subscribe` в v1 не обрабатываем —
показываем как недоступные.

### 3.4 Поиск

Ссылка `rel="search"` ведёт на OpenSearch description (`application/opensearchdescription+xml`),
откуда берём шаблон URL с `{searchTerms}`. Некоторые каталоги вместо этого дают
готовый шаблон прямо в `href` — поддержать оба случая.

### 3.5 Аутентификация и безопасность

- HTTP Basic: логин и пароль — **только в Keychain**, в SQLite лежит ссылка на элемент.
- Требуем HTTPS; для http — явное предупреждение с подтверждением пользователя
  (некоторые домашние Calibre-серверы работают по http в локальной сети).
- Каталоги **не зашиты в приложении** — пользователь добавляет URL сам. Приложение
  не поставляется со списком источников.
- Загруженный файл проверяем: реальный ли это ZIP/XML, совпадает ли с заявленным
  типом. Сервер может отдать HTML-страницу ошибки с кодом 200.
- Редиректы: разрешаем максимум 5, не переходим с https на http.

### 3.6 Загрузки

`URLSession` с фоновой конфигурацией — скачивание продолжается при уходе приложения
в фон. Очередь с ограничением 2 параллельных загрузки. Докачка по
`Range` при наличии `Accept-Ranges`. После скачивания — тот же путь импорта, что и
у локального файла, включая проверку по `content_hash` на дубль.

## 4. Импорт

Точки входа:
- `UIDocumentPickerViewController` — «Добавить книги» из Files;
- **Open in place**: `LSSupportsOpeningDocumentsInPlace = false`, `CFBundleDocumentTypes`
  для `org.idpf.epub-container` и своего UTI для FB2 — приложение появляется в
  «Открыть в…» из Safari, Telegram, Mail;
- Drag & drop на окно (iPad);
- Загрузка из OPDS.

Свой UTI для FB2 (системного нет):

```xml
<key>UTExportedTypeDeclarations</key>
<array><dict>
  <key>UTTypeIdentifier</key><string>ru.mbook.fb2</string>
  <key>UTTypeConformsTo</key><array><string>public.xml</string></array>
  <key>UTTypeDescription</key><string>FictionBook 2</string>
  <key>UTTypeTagSpecification</key>
  <dict><key>public.filename-extension</key><array><string>fb2</string></array></dict>
</dict></array>
```

Конвейер импорта: копия во временную папку → определение формата по содержимому
(а не по расширению) → SHA-256 → проверка дубля → разбор метаданных и обложки →
перенос в `Books/<uuid>/` → запись в БД → фоновая индексация `char_count`.

Импорт пачки в 500 книг должен работать: прогресс, отмена, обработка ошибок по одной
книге без остановки всей операции.

## 5. Научные сведения, список литературы, BibTeX и RIS (ADR-118)

### 5.1 Запись книги

`BookRecord.scholarly` — необязательный объект `ScholarlyMetadata`, все поля необязательные:

```json
"scholarly": {
  "type": "article",            // article|book|chapter|preprint|proceedings|thesis|report|other; неизвестное → other
  "doi": "10.5555/PhysRevD.76.013009",
  "arxiv": "0704.0001",         // без «arXiv:»; старый вид — "hep-th/9901001"
  "container": "Physical Review D",
  "volume": "76", "issue": "1", "pages": "013009",
  "place": "М.",                // город — для ГОСТ
  "editors": ["…"],
  "people": [{"family": "…", "given": "…"}],  // разобранные имена от Crossref/arXiv
  "url": "https://arxiv.org/abs/0704.0001",
  "issn": "…"
},
"scholarlyUpdatedAt": "2026-11-08T10:00:00Z"
```

Год и издательство — общие поля `year` и `publisher`. `scholarlyUpdatedAt` ставит только
правка в редакторе (в том числе года или издательства) и импорт по идентификатору. DOI,
найденный в самом файле при импорте, отметки не получает. Старый JSON без этих полей
читается как раньше.

Откуда DOI в файле:
- EPUB — `dc:identifier` и `dc:source`: `doi:10.…`, `urn:doi:…`, ссылка doi.org,
  `opf:scheme="DOI"`;
- PDF — сведения документа, XMP (`prism:doi`, `dc:identifier`, `pdfx:doi`, `crossmark:doi`),
  текст первых двух страниц до заголовка списка литературы.

Печатные страницы EPUB — `nav` с `epub:type="page-list"` (EPUB 3), иначе `pageList` в NCX
(EPUB 2). Ссылки вне spine пропускаются.

### 5.2 Синхронизация

В `BookSyncState` есть блок `scholarly` (`SyncedScholarly`):
`{metadata, year, publisher, title?, authors?, updatedAt}`. Название и авторы входят в блок,
только если у записи есть научные сведения. Блок едет целиком, побеждает больший `updatedAt`.
Старые версии блока не знают и пропускают его.

### 5.3 `references.json`

Рядом с книгой (`Books/<uuid>/references.json`):

```json
{
  "key": "<layoutKey>",          // у листов PDF/DjVu — "pages-<layoutKey>"
  "bibliography": {              // null — искали и не нашли
    "version": 1,
    "style": "numbered",         // numbered | authorYear
    "heading": "Список литературы",
    "startText": 12,             // глава или страница, где начинается раздел
    "entries": [{"id": 0, "number": 1, "text": "…", "authorsKey": "иванов и и",
                 "firstAuthor": "Иванов", "year": 2019, "yearSuffix": null,
                 "doi": "…", "arxiv": null, "url": null}]
  }
}
```

Другой ключ или другая `version` — список ищется заново.

### 5.4 Экспорт

- `.bib` — UTF-8. Ключ `фамилия-латиницей + год + первое значимое слово названия`, без
  повторов (`…a`, `…b`). Страницы `10--20`, организация в `{{…}}`, спецсимволы экранированы.
- `.ris` — концы строк CRLF, записи через пустую строку, `TY  - JOUR|BOOK|CHAP|CPAPER|THES|RPRT|UNPB|GEN`,
  `ER  - ` в конце записи.
- Аудиокниги и комиксы не выгружаются.

### 5.5 Настройки (UserDefaults)

| Ключ | Что | По умолчанию |
|---|---|---|
| `scholarly.email` | адрес для Unpaywall и подписи запросов | пусто |
| `scholarly.unpaywall` | искать открытые версии в Unpaywall | выключено |
| `scholarly.signRequests` | `mailto:` в User-Agent | выключено |
| `scholarly.citationStyle` | `gost2008`, `gost2018`, `apa7`, `bibtex` | `gost2008` |
| `scholarly.arxivFormat` | статьи arXiv: `html` (книгой из HTML-версии) или `pdf` (ADR-123) | `html` |
| `scholarly.arxivCheckedAt` | когда проверяли версии препринтов на полке — раз в неделю (ADR-123) | — |

Unpaywall и подпись запросов работают, только если адрес похож на почту.

### 5.6 arXiv: книга из HTML-версии и ленты (ADR-123)

EPUB, собранный из HTML-версии статьи (`ArXivHTML.epub`), — обычный EPUB 3 из `EPUBWriter`:

- `dc:identifier` — `doi:10.48550/arXiv.<номер без версии>`, `dc:source` —
  `https://arxiv.org/abs/<номер с версией>`, `dc:publisher` — `arXiv`;
- `text/1.xhtml` — название, авторы, ссылка на arXiv, «Abstract» и текст до первого раздела;
  дальше по главе на раздел, приложение и список литературы (`<h2>References</h2>`, записи —
  `<p class="bibitem">[N] …</p>`);
- формулы — MathML (`xmlns="http://www.w3.org/1998/Math/MathML"`, `display`, `alttext`,
  `semantics` с `annotation encoding="application/x-tex"`); глава с формулами — `properties="mathml"`
  в манифесте;
- сноски — `<a epub:type="noteref" href="#fnN">` и `<aside epub:type="footnote" id="fnN">` в
  конце главы;
- картинки — `images/N.png|jpg|gif|webp`.

Лента-подписка на запрос arXiv — обычная `ArticleFeed` (§ лент ADR-067): `url` —
`https://export.arxiv.org/api/query?search_query=…&sortBy=submittedDate&sortOrder=descending&max_results=50`,
`fullText` — `feedOnly`, `siteURL` — `https://arxiv.org`. Записи лент с хостом arXiv
хранятся в `knownIDs` как `arxiv:<номер без версии>` (`arxiv:2401.04088`,
`arxiv:hep-th/9901001`).
