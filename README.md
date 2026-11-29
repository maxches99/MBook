# MBook

Читалка EPUB, FB2, MOBI/AZW3, PDF, DjVu, DOC/DOCX, TXT, комиксов (CBZ/CBR/CB7) и аудиокниг
(M4B/MP3) для iOS / iPadOS и macOS. Нативный рендеринг текста (CoreText / TextKit 2),
локальная библиотека, подключаемые OPDS-каталоги.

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
