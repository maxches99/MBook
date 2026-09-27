# MBook

Читалка EPUB, FB2, MOBI/AZW3, PDF, DjVu, DOC/DOCX, TXT, комиксов (CBZ/CBR/CB7) и аудиокниг
(M4B/MP3) для iOS / iPadOS и macOS. Нативный рендеринг текста (CoreText / TextKit 2),
локальная библиотека, подключаемые OPDS-каталоги.

## Статус

MVP: приложение собирается, ставится на симулятор и читает книги. Сделан сквозной
срез — импорт → парсинг → вёрстка → страница → сохранение позиции. Подробности
и что осталось — в [docs/ROADMAP.md](docs/ROADMAP.md).

```bash
make test    # юнит-тесты пакета, без симулятора
make build   # сборка приложения
make run     # установить и запустить на симуляторе
```

## Решения, зафиксированные на старте

| Вопрос | Решение |
|---|---|
| Рендеринг текста | Нативный: CoreText для пагинации, TextKit 2 / CTFrame для отрисовки. Без WKWebView |
| Скоуп v1 | Локальная библиотека + читалка + OPDS-каталоги |
| Дистрибуция | Для себя и узкого круга: sideload / TestFlight. App Store — не цель v1 |
| Минимальная ОС | iOS / iPadOS 17.0 |
| Язык и UI | Swift 6, SwiftUI-оболочка + UIKit-слой для страницы книги |
| Зависимости | Минимум: ZIPFoundation, GRDB. Остальное — своё |

## Документы

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — модули, движок вёрстки, модель данных
- [docs/FORMATS.md](docs/FORMATS.md) — EPUB, FB2, OPDS: что парсим и где грабли
- [docs/ROADMAP.md](docs/ROADMAP.md) — этапы с критериями готовности
- [docs/DECISIONS.md](docs/DECISIONS.md) — журнал архитектурных решений

## Non-goals v1

Не делаем, сознательно:

- DRM (Adobe ADEPT, LCP) — детектим и честно сообщаем, что файл защищён
- Media overlays (EPUB с озвучкой)
- Синхронизация через CloudKit — пока общая папка в iCloud Drive (ADR-027)
- Редактирование книг, конвертация форматов
