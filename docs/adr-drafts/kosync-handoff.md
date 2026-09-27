## ADR-XXX. KOReader Sync: место чтения с Kindle и Kobo через сервер kosync

**Дата:** 2026-09-27 · **Статус:** принято

**Контекст.** Кроме iPhone и Mac книгу часто читают на e-ink: Kindle, Kobo,
PocketBook с KOReader. У KOReader своя синхронизация места — простой HTTP-сервер
kosync (публичный sync.koreader.rocks или свой koreader-sync-server). Общая папка
(ADR-027) до читалки не доходит, а kosync — доходит.

**Решение.** MBook говорит с kosync на его языке (`MBookSync/KOSync.swift`):

- API: `POST /users/create`, `GET /users/auth`, `PUT /syncs/progress`,
  `GET /syncs/progress/:document`; заголовки `Accept: application/vnd.koreader.v1+json`,
  `x-auth-user` и `x-auth-key` = MD5 пароля. Пароль не хранится и не уходит в сеть —
  в Связку ключей (`MBook.KOSync`) кладём его MD5, ровно то, что шлёт KOReader.
- **Документ** называется как у KOReader. По умолчанию «partial MD5» (`Document:fastDigest`):
  MD5 от кусков по 1024 байта со смещений `lshift(1024, 2*i)`, i = −1…10; кусок у
  конца файла короче — берётся как есть, смещение за концом — стоп. Тонкость:
  `lshift` — это `bit.lshift` LuaJIT, 32-битный, счётчик сдвига по модулю 32. При
  i = −1 сдвиг на −2 превращается в сдвиг на 30, и 1024 << 30 переполняется в ноль —
  первый кусок берётся **с начала файла**, а не с 256 байт. Итого смещения 0, 1 КБ,
  4 КБ, 16 КБ … 1 ГБ. Тест сверяет реализацию с эталоном, написанным прямо по
  циклу KOReader с этой семантикой сдвига, на файлах от 0 байт до 4 МБ.
  Второй способ — MD5 имени файла (настройка «Filename» в KOReader); для него
  при импорте теперь запоминается исходное имя (`BookRecord.originalFileName`).
  Файл книги в библиотеке хранится байт в байт, поэтому хеш совпадает с тем же
  файлом на читалке.
- **Место.** Главное — `percentage`, доля книги. `progress` у KOReader — xpointer
  crengine для текста (`/body/DocFragment[N]/body/…`, N — файл spine EPUB с единицы)
  и номер страницы для PDF. Отправляем `/body/DocFragment[spine+1].0` — начало
  главы, как пункт оглавления KOReader: путь глубже идёт по DOM исходного XHTML,
  которого после разбора у нас нет, а неверный путь KOReader не разрешит вовсе.
  Принимаем: главу из xpointer, а место внутри неё — по доле книги через наши веса
  глав (доля за пределами главы прижимается к её краю); нет xpointer — по доле.
  У FB2 и прочих разметку KOReader строит по-своему, туда уходит доля строкой.
- **Когда.** При открытии книги и возвращении в приложение — забрать; при закрытии
  книги и сворачивании — отправить, если место сдвинулось с прошлого раза. Если
  на сервере дальше (больше чем на 0,5 %) и записала это не эта читалка — плашка
  «KOReader (Kindle): 63 % · Перейти», та же, что для места с другого устройства
  MBook; из-под пальца книга не прыгает.
- **Настройки** (iOS: «Настройки → KOReader», Mac: вкладка «Синхронизация»):
  сервер, логин и пароль, «Войти», «Зарегистрироваться», «Проверить вход», «Выйти»,
  способ опознавания книг, переключатель автосинхронизации. Сервер не подставляется
  сам: пока пользователь его не вписал (или не нажал «Использовать
  sync.koreader.rocks»), ни логин, ни MD5 пароля никуда не уходят.

**Ограничения.** Точность в сторону KOReader — глава (там откроется её начало),
в обратную — глава плюс доля. Работает в текстовой читалке; PDF и EPUB с
фиксированной вёрсткой пока не отправляют и не забирают место (формат progress
для PDF уже реализован). Книги, добавленные до этой версии, в режиме «Filename»
опознаются по содержимому — исходного имени у них нет. Ошибки сети при открытии
молчат: плашки просто не будет; ошибка отправки видна в настройках.

### ROADMAP

- [x] KOReader Sync: место чтения с Kindle, Kobo и PocketBook через сервер kosync —
      partial MD5 как у KOReader, xpointer главы, плашка «KOReader (Kindle): 63 % · Перейти»

### Strings

- "Неверный логин или пароль" → "Wrong username or password"
- "Такой пользователь уже зарегистрирован — войдите" → "This user is already registered — sign in instead"
- "Сервер ответил ошибкой %lld" → "The server returned error %lld"
- "Адрес сервера не похож на ссылку" → "The server address doesn't look like a link"
- "Зарегистрировались и вошли" → "Registered and signed in"
- "Вход выполнен" → "Signed in"
- "Вход в порядке" → "Sign-in works"
- "Сервер" → "Server"
- "Использовать sync.koreader.rocks" → "Use sync.koreader.rocks"
- "Вход" → "Account"
- "Отправлять и забирать место чтения" → "Send and fetch reading position"
- "Как опознавать книги" → "Identify books by"
- "По содержимому (Binary)" → "Contents (Binary)"
- "По имени файла (Filename)" → "File name (Filename)"
- "Проверить вход" → "Check sign-in"
- "Выйти" → "Sign out"
- "Войти" → "Sign in"
- "Зарегистрироваться" → "Register"
- "Связываюсь с сервером…" → "Contacting the server…"
- "Место чтения переносится между MBook и KOReader на Kindle, Kobo или PocketBook через сервер синхронизации KOReader — публичный или свой. В KOReader включите «Синхронизация прогресса» с тем же сервером и логином и тем же способом опознавания книг; файл книги должен быть тем же самым. Пароль не хранится — только его MD5 в Связке ключей, как у KOReader." → "Your reading position moves between MBook and KOReader on Kindle, Kobo or PocketBook through a KOReader sync server — the public one or your own. In KOReader, turn on “Progress sync” with the same server, username and book identification method; the book file must be the very same. The password isn't stored — only its MD5, in the Keychain, just like KOReader does."
