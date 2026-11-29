# MBook

Читалка EPUB, FB2, MOBI/AZW3, PDF, DjVu, DOC/DOCX, TXT, комиксов (CBZ/CBR/CB7) и аудиокниг
(M4B/MP3) для iOS / iPadOS и macOS. Нативный рендеринг текста (CoreText / TextKit 2),
локальная библиотека, подключаемые OPDS-каталоги.

## Скриншоты

<p align="center">
  <img src="docs/screenshots/iphone-library.jpg" width="200" alt="Библиотека на iPhone">
  <img src="docs/screenshots/iphone-book.png" width="200" alt="«Война и мир»: страница книги">
  <img src="docs/screenshots/iphone-footnote.png" width="200" alt="Сноска во всплывающем окне">
  <img src="docs/screenshots/iphone-comic.jpg" width="200" alt="Комикс Little Nemo на iPhone">
</p>

<p align="center">
  <img src="docs/screenshots/ipad-book.png" width="820" alt="«Алиса в Стране чудес» разворотом на iPad, с иллюстрацией Тенниела">
</p>

<p align="center">
  <img src="docs/screenshots/ipad-library.jpg" height="400" alt="Библиотека на iPad">
  <img src="docs/screenshots/ipad-comic.jpg" height="400" alt="Комикс Little Nemo in Slumberland на iPad">
</p>

<sub>На скриншотах — произведения в общественном достоянии: «Война и мир» (az.lib.ru),
книги [Standard Ebooks](https://standardebooks.org) с обложками и иллюстрациями оттуда же,
воскресные выпуски «Little Nemo in Slumberland» Уинзора Маккея 1905 года
([Wikimedia Commons](https://commons.wikimedia.org/wiki/Category:Little_Nemo_in_Slumberland,_1905)).</sub>

## Статус

Приложение для себя и узкого круга: iPhone, iPad, Mac и Apple Watch. Что сделано
и что впереди — в [docs/ROADMAP.md](docs/ROADMAP.md), почему так — в
[docs/DECISIONS.md](docs/DECISIONS.md).

## Сборка

Нужны Xcode 16+ и [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`):
`MBook.xcodeproj` не хранится в git, а генерируется из `project.yml`.

```bash
make test      # юнит-тесты пакета MBookKit, без симулятора
make build     # сгенерировать проект и собрать приложение для iOS
make run       # установить и запустить на симуляторе
make mac-run   # собрать и запустить версию для Mac
```

Для симулятора подпись не нужна. Для устройства — своя команда в `Config/Local.xcconfig`
(образец — `Config/Local.xcconfig.example`, сам файл в git не попадает). Идентификаторы
бандлов и App Group начинаются с `com.maxchesnikov` — в форке их
придётся заменить на свои в `project.yml`, `*.entitlements` и `Info.plist`.

## Решения, зафиксированные на старте

| Вопрос | Решение |
|---|---|
| Рендеринг текста | Нативный: CoreText для пагинации, TextKit 2 / CTFrame для отрисовки. Без WKWebView |
| Скоуп v1 | Локальная библиотека + читалка + OPDS-каталоги |
| Дистрибуция | Для себя и узкого круга: sideload / TestFlight. App Store — не цель v1 |
| Минимальная ОС | iOS / iPadOS 17.0 |
| Язык и UI | Swift 6, SwiftUI-оболочка + UIKit-слой для страницы книги |
| Зависимости | Без сторонних пакетов: системные фреймворки и libarchive из SDK, остальное — своё |

## Документы

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — модули, движок вёрстки, модель данных
- [docs/FORMATS.md](docs/FORMATS.md) — EPUB, FB2, OPDS: что парсим и где грабли
- [docs/ROADMAP.md](docs/ROADMAP.md) — этапы с критериями готовности
- [docs/DECISIONS.md](docs/DECISIONS.md) — журнал архитектурных решений

## Non-goals v1

Не делаем, сознательно:

- DRM (Adobe ADEPT, LCP) — детектим и честно сообщаем, что файл защищён
- Синхронизация через CloudKit — пока общая папка в iCloud Drive (ADR-027)
- Редактирование книг, конвертация форматов

## Лицензия

Код — [MIT](LICENSE). Встроенные данные (шаблоны переносов, частотные списки слов)
распространяются на своих условиях — см. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
