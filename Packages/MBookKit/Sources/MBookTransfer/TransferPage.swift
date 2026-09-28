import Foundation

/// Страница в браузере компьютера: вход по коду, загрузка перетаскиванием,
/// список книг полки. Всё встроено — ни шрифтов, ни скриптов со стороны.
/// Язык — по `Accept-Language`: русский, если он первый среди русского и
/// английского, иначе английский.
public enum TransferPage {
    public enum Language: String, Sendable { case ru, en }

    public static func language(for head: HTTPRequestHead) -> Language {
        for tag in head.preferredLanguages {
            if tag.hasPrefix("ru") { return .ru }
            if tag.hasPrefix("en") { return .en }
        }
        return head.preferredLanguages.isEmpty ? .ru : .en
    }

    struct Strings: Encodable {
        var lang: String
        var title: String
        var subtitle: String
        var dropHint: String
        var choose: String
        var formats: String
        var uploads: String
        var books: String
        var download: String
        var empty: String
        var waiting: String
        var imported: String
        var duplicate: String
        var failed: String
        var tooLarge: String
        var notBook: String
        var network: String
        var denied: String
        var pinTitle: String
        var pinHint: String
        var pinButton: String
        var pinWrong: String
        var pinChanged: String
        var audio: String
    }

    static func strings(_ language: Language) -> Strings {
        switch language {
        case .ru:
            Strings(
                lang: "ru",
                title: "Передача книг в MBook",
                subtitle: "Книги попадут на полку, пока на телефоне открыт экран «Передача по Wi-Fi».",
                dropHint: "Перетащите файлы книг сюда",
                choose: "или выберите на компьютере",
                formats: "EPUB, FB2, MOBI/AZW3, PDF, DjVu, DOC/DOCX, TXT, RTF, комиксы CBZ/CBR, аудиокниги M4B/MP3",
                uploads: "Загрузки",
                books: "На полке",
                download: "Скачать",
                empty: "Полка пуста.",
                waiting: "Ждёт очереди",
                imported: "Добавлена",
                duplicate: "Уже на полке",
                failed: "Не удалось",
                tooLarge: "Файл слишком большой",
                notBook: "Это не книга",
                network: "Связь прервалась — экран передачи на телефоне закрыт?",
                denied: "Нужен код с экрана телефона — обновите страницу.",
                pinTitle: "Код с экрана телефона",
                pinHint: "Откройте в MBook «Передача по Wi-Fi» и введите шесть цифр, которые там показаны.",
                pinButton: "Войти",
                pinWrong: "Код не подошёл. Осталось попыток: {n}.",
                pinChanged: "Слишком много попыток — код сменился. Посмотрите новый на экране телефона.",
                audio: "аудиокнига"
            )
        case .en:
            Strings(
                lang: "en",
                title: "Send books to MBook",
                subtitle: "Books go to the shelf while the Wi-Fi Transfer screen is open on the phone.",
                dropHint: "Drop book files here",
                choose: "or choose them on this computer",
                formats: "EPUB, FB2, MOBI/AZW3, PDF, DjVu, DOC/DOCX, TXT, RTF, CBZ/CBR comics, M4B/MP3 audiobooks",
                uploads: "Uploads",
                books: "On the shelf",
                download: "Download",
                empty: "The shelf is empty.",
                waiting: "Waiting",
                imported: "Added",
                duplicate: "Already on the shelf",
                failed: "Failed",
                tooLarge: "The file is too large",
                notBook: "Not a book",
                network: "Connection lost — is the transfer screen still open on the phone?",
                denied: "Enter the code from the phone screen — reload the page.",
                pinTitle: "Code from the phone screen",
                pinHint: "Open Wi-Fi Transfer in MBook and enter the six digits shown there.",
                pinButton: "Sign in",
                pinWrong: "Wrong code. Attempts left: {n}.",
                pinChanged: "Too many attempts — the code has changed. Check the phone screen for the new one.",
                audio: "audiobook"
            )
        }
    }

    // MARK: - Вход

    public static func login(_ language: Language, message: String? = nil) -> String {
        let s = strings(language)
        let error = message.map { "<p class=\"error\">\(escape($0))</p>" } ?? ""
        return """
        <!doctype html>
        <html lang="\(s.lang)"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(s.title))</title>
        <style>\(style)</style></head>
        <body><main class="narrow">
        <h1>\(escape(s.title))</h1>
        <form method="post" action="/login" class="card">
        <label for="pin">\(escape(s.pinTitle))</label>
        <input id="pin" name="pin" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]*" maxlength="7" autofocus required>
        <p class="hint">\(escape(s.pinHint))</p>
        \(error)
        <button type="submit">\(escape(s.pinButton))</button>
        </form></main></body></html>
        """
    }

    public static func wrongPIN(_ language: Language, attemptsLeft: Int) -> String {
        strings(language).pinWrong.replacingOccurrences(of: "{n}", with: String(attemptsLeft))
    }

    public static func pinChanged(_ language: Language) -> String { strings(language).pinChanged }

    // MARK: - Главная

    public static func main(_ language: Language, maxFileSize: Int64) -> String {
        let s = strings(language)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        // В <script> — JSON, где «<» заменено, чтобы строка не закрыла тег.
        let json = String(data: (try? encoder.encode(s)) ?? Data("{}".utf8), encoding: .utf8)?
            .replacingOccurrences(of: "<", with: "\\u003c") ?? "{}"
        return """
        <!doctype html>
        <html lang="\(s.lang)"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(s.title))</title>
        <style>\(style)</style></head>
        <body><main>
        <h1>\(escape(s.title))</h1>
        <p class="hint">\(escape(s.subtitle))</p>
        <label id="drop" class="drop">
        <input id="files" type="file" multiple hidden>
        <strong>\(escape(s.dropHint))</strong>
        <span class="link">\(escape(s.choose))</span>
        <small>\(escape(s.formats))</small>
        </label>
        <section id="uploadsSection" hidden><h2>\(escape(s.uploads))</h2><ul id="uploads" class="list"></ul></section>
        <section><h2>\(escape(s.books)) <span id="count" class="muted"></span></h2><ul id="books" class="list"></ul></section>
        </main>
        <script>
        const T = \(json);
        const MAX = \(maxFileSize);
        \(script)
        </script></body></html>
        """
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// Политика для страниц: только свой адрес, встроенные скрипт и стили.
    static let contentSecurityPolicy =
        "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; "
        + "form-action 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'"

    private static let style = """
    :root{color-scheme:light dark;--bg:#f6f5f2;--card:#fff;--fg:#1d1d1f;--muted:#6e6e73;--line:#e2e0da;--accent:#b4531f;--ok:#2e7d32;--bad:#c62828}
    @media (prefers-color-scheme:dark){:root{--bg:#1c1c1e;--card:#2c2c2e;--fg:#f2f2f7;--muted:#a1a1a6;--line:#3a3a3c;--accent:#ff9f58;--ok:#66bb6a;--bad:#ef5350}}
    *{box-sizing:border-box}
    body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}
    main{max-width:760px;margin:0 auto;padding:32px 20px 64px}
    main.narrow{max-width:420px}
    h1{font-size:28px;margin:0 0 6px}
    h2{font-size:18px;margin:32px 0 10px}
    .hint,.muted,small{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:20px;display:flex;flex-direction:column;gap:12px;margin-top:20px}
    label[for=pin]{font-weight:600}
    input[name=pin]{font-size:32px;letter-spacing:.3em;text-align:center;padding:10px;border-radius:10px;border:1px solid var(--line);background:var(--bg);color:var(--fg);font-variant-numeric:tabular-nums}
    button{font:inherit;font-weight:600;padding:10px 16px;border:0;border-radius:10px;background:var(--accent);color:#fff;cursor:pointer}
    .error{color:var(--bad);margin:0}
    .drop{display:flex;flex-direction:column;align-items:center;gap:6px;text-align:center;margin-top:20px;padding:40px 20px;border:2px dashed var(--line);border-radius:16px;background:var(--card);cursor:pointer;transition:border-color .15s,background .15s}
    .drop.over{border-color:var(--accent);background:color-mix(in srgb,var(--accent) 8%,var(--card))}
    .drop strong{font-size:20px}
    .link{color:var(--accent)}
    .list{list-style:none;margin:0;padding:0;background:var(--card);border:1px solid var(--line);border-radius:14px;overflow:hidden}
    .list li{display:flex;align-items:center;gap:12px;padding:12px 16px;border-top:1px solid var(--line)}
    .list li:first-child{border-top:0}
    .grow{flex:1;min-width:0}
    .name{font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .sub{font-size:13px;color:var(--muted)}
    progress{width:100%;height:6px;accent-color:var(--accent)}
    .ok{color:var(--ok)}.bad{color:var(--bad)}
    a.button{color:var(--accent);text-decoration:none;font-weight:600;white-space:nowrap}
    """

    private static let script = """
    const $ = id => document.getElementById(id);
    const drop = $('drop'), input = $('files');
    const queue = [];
    let busy = false;
    function size(n){ if(n<1024) return n+' B'; if(n<1048576) return (n/1024).toFixed(0)+' KB'; if(n<1073741824) return (n/1048576).toFixed(1)+' MB'; return (n/1073741824).toFixed(2)+' GB'; }
    function el(tag, cls, text){ const e=document.createElement(tag); if(cls) e.className=cls; if(text!==undefined) e.textContent=text; return e; }
    function add(files){
      $('uploadsSection').hidden = false;
      for (const file of files){
        const li = el('li'), box = el('div','grow');
        const name = el('div','name',file.name), sub = el('div','sub',size(file.size)+' · '+T.waiting), bar = el('progress');
        bar.max = 1; bar.value = 0;
        box.append(name, sub, bar); li.append(box); $('uploads').prepend(li);
        if (file.size > MAX){ finish({sub,bar}, file, 'bad', T.tooLarge); continue; }
        queue.push({file, sub, bar});
      }
      next();
    }
    function finish(item, file, cls, text){ item.bar.remove(); item.sub.className='sub '+cls; item.sub.textContent=size(file.size)+' · '+text; }
    function next(){
      if (busy || !queue.length) return;
      busy = true;
      const item = queue.shift(), file = item.file;
      const xhr = new XMLHttpRequest();
      xhr.open('PUT', '/upload?name=' + encodeURIComponent(file.name));
      xhr.upload.onprogress = e => { if (e.lengthComputable){ item.bar.value = e.loaded/e.total; item.sub.textContent = size(e.loaded)+' / '+size(e.total); } };
      xhr.upload.onload = () => { item.bar.removeAttribute('value'); };
      xhr.onload = () => {
        let r = {}; try { r = JSON.parse(xhr.responseText); } catch(e) {}
        if (xhr.status === 401) finish(item, file, 'bad', T.denied);
        else if (r.status === 'imported') finish(item, file, 'ok', T.imported + (r.title ? ' — ' + r.title : ''));
        else if (r.status === 'duplicate') finish(item, file, 'ok', T.duplicate + (r.title ? ' — ' + r.title : ''));
        else if (xhr.status === 413) finish(item, file, 'bad', T.tooLarge);
        else if (xhr.status === 415) finish(item, file, 'bad', T.notBook);
        else finish(item, file, 'bad', T.failed + (r.message ? ': ' + r.message : ''));
        busy = false; loadBooks(); next();
      };
      xhr.onerror = () => { finish(item, file, 'bad', T.network); busy = false; next(); };
      xhr.send(file);
    }
    input.addEventListener('change', () => { add(input.files); input.value=''; });
    ['dragenter','dragover'].forEach(t => document.addEventListener(t, e => { e.preventDefault(); drop.classList.add('over'); }));
    ['dragleave','drop'].forEach(t => document.addEventListener(t, e => { e.preventDefault(); if (t==='drop' || e.target===drop) drop.classList.remove('over'); }));
    document.addEventListener('drop', e => { if (e.dataTransfer && e.dataTransfer.files.length) add(e.dataTransfer.files); });
    async function loadBooks(){
      let list = [];
      try { const r = await fetch('/api/books', {cache:'no-store'}); if (!r.ok) return; list = await r.json(); } catch(e) { return; }
      const ul = $('books'); ul.replaceChildren();
      $('count').textContent = list.length ? '· ' + list.length : '';
      if (!list.length){ const li = el('li','muted',T.empty); ul.append(li); return; }
      for (const b of list){
        const li = el('li'), box = el('div','grow');
        const meta = [b.authors, b.format === 'audio' ? T.audio : b.format.toUpperCase(), size(b.size)].filter(Boolean).join(' · ');
        box.append(el('div','name',b.title), el('div','sub',meta)); li.append(box);
        if (b.downloadable){ const a = el('a','button',T.download); a.href='/books/'+b.id+'/file'; li.append(a); }
        ul.append(li);
      }
    }
    loadBooks();
    """
}
