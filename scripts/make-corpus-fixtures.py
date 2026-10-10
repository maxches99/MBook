#!/usr/bin/env python3
"""Синтетический корпус проблемных книг для тестов (ARCHITECTURE §11).

Каждая книга воспроизводит одну беду, встреченную в реальных файлах или
типичную для конвертеров: кодировки FB2, кривая разметка, пути в архиве,
вложенное оглавление, DRM и обфускация шрифтов, битые картинки. Реальные книги
в репозиторий не кладём — только такие копии «по мотивам».

    scripts/make-corpus-fixtures.py        # пересобрать Tests/.../Fixtures/Corpus
    scripts/make-corpus-fixtures.py --only epub-mathml.epub   # одну книгу, остальные не трогать

Ожидания для тестов — в `expected.json` рядом: статус проверки и обязательные
предупреждения. Меняете книгу — меняйте ожидание.
"""
import base64, json, os, sys, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "Packages/MBookKit/Tests/MBookKitTests/Fixtures/Corpus")
EXPECTED = {}

# Однопиксельный PNG — настоящая картинка для проверки ресурсов.
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)

PARAGRAPHS = [
    "Прошло уже больше месяца с тех пор, как он вернулся в город, и всё это время дождь не прекращался ни на день.",
    "— Ты опять за своё? — спросила она, не отрываясь от книги. — Я думала, мы договорились.",
    "Ветер гнал по мостовой жёлтые листья, и фонари отражались в лужах длинными дрожащими полосами.",
]


def text(n=12):
    return [PARAGRAPHS[i % len(PARAGRAPHS)] for i in range(n)]


def expect(name, status="ok", warnings=(), **checks):
    EXPECTED[name] = {"status": status, "warnings": list(warnings), **checks}


# ---------------------------------------------------------------- FB2

def fb2(body, title="Тестовая книга", extra="", declaration='<?xml version="1.0" encoding="utf-8"?>'):
    return f"""{declaration}
<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
<description><title-info><genre>prose</genre><author><first-name>Иван</first-name><last-name>Тестов</last-name></author>
<book-title>{title}</book-title><lang>ru</lang></title-info></description>
{body}{extra}</FictionBook>"""


def sections(count=3, paragraphs=10):
    return "<body>" + "".join(
        f'<section id="s{i}"><title><p>Глава {i}</p></title>' + "".join(f"<p>{p}</p>" for p in text(paragraphs)) + "</section>"
        for i in range(1, count + 1)
    ) + "</body>"


def write(name, data):
    with open(os.path.join(OUT, name), "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode("utf-8"))


def make_fb2():
    write("fb2-utf8.fb2", fb2(sections()))
    expect("fb2-utf8.fb2", chapters=3)

    write("fb2-cp1251.fb2", fb2(sections(), declaration='<?xml version="1.0" encoding="windows-1251"?>').encode("cp1251"))
    expect("fb2-cp1251.fb2", chapters=3, contains="дождь не прекращался")

    # cp1251 без объявления кодировки — так бывает у старых конвертеров.
    write("fb2-cp1251-undeclared.fb2", fb2(sections(), declaration='<?xml version="1.0"?>').encode("cp1251"))
    expect("fb2-cp1251-undeclared.fb2", chapters=3, contains="дождь не прекращался")

    write("fb2-utf16.fb2", fb2(sections(), declaration='<?xml version="1.0" encoding="utf-16"?>').encode("utf-16"))
    expect("fb2-utf16.fb2", chapters=3, contains="дождь не прекращался")

    write("fb2-bom.fb2", b"\xef\xbb\xbf" + fb2(sections()).encode("utf-8"))
    expect("fb2-bom.fb2", chapters=3)

    buffer = fb2(sections()).encode("utf-8")
    with zipfile.ZipFile(os.path.join(OUT, "fb2-zipped.fb2.zip"), "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("Тестов. Книга.fb2", buffer)
    expect("fb2-zipped.fb2.zip", chapters=3)

    # Тело без секций — вся книга одной главой.
    write("fb2-no-sections.fb2", fb2("<body>" + "".join(f"<p>{p}</p>" for p in text(30)) + "</body>"))
    expect("fb2-no-sections.fb2", chapters=1)

    # Сноски: одна настоящая, одна ведёт в никуда.
    notes = ('<body name="notes"><section id="n1"><title><p>1</p></title><p>Текст сноски.</p></section></body>')
    body = ("<body><section><p>Слово<a l:href=\"#n1\" type=\"note\">1</a> и ещё<a l:href=\"#n2\" type=\"note\">2</a>.</p>"
            + "".join(f"<p>{p}</p>" for p in text(6)) + "</section></body>")
    write("fb2-notes.fb2", fb2(body + notes))
    expect("fb2-notes.fb2", "warn", ["сноски"])

    # Картинки: одна в порядке, одна с битым base64.
    good = base64.b64encode(PNG).decode()
    body = ('<body><section><p>До картинки.</p><image l:href="#good.png"/><p>Между.</p><image l:href="#bad.png"/>'
            + "".join(f"<p>{p}</p>" for p in text(4)) + "</section></body>")
    binaries = (f'<binary id="good.png" content-type="image/png">{good}</binary>'
                '<binary id="bad.png" content-type="image/png">не base64 вовсе!!</binary>')
    write("fb2-images.fb2", fb2(body, extra=binaries))
    expect("fb2-images.fb2", "warn", ["картинки"])

    # Стихи, эпиграф, цитата, подзаголовок, пустые строки.
    body = """<body><section><title><p>Стихи</p></title>
<epigraph><p>Эпиграф к главе.</p><text-author>Автор эпиграфа</text-author></epigraph>
<poem><title><p>Зимнее утро</p></title><stanza><v>Мороз и солнце; день чудесный!</v><v>Ещё ты дремлешь, друг прелестный —</v></stanza>
<stanza><v>Пора, красавица, проснись:</v><v>Открой сомкнуты негой взоры</v></stanza><text-author>А. С. Пушкин</text-author></poem>
<empty-line/><subtitle>* * *</subtitle><cite><p>Цитата в тексте.</p></cite><p>Конец.</p></section></body>"""
    write("fb2-poetry.fb2", fb2(body))
    expect("fb2-poetry.fb2", contains="Мороз и солнце")

    # Файл оборван на середине — книга всё равно должна открыться с тем, что есть.
    full = fb2(sections(3, 20))
    write("fb2-truncated.fb2", full[: int(len(full) * 0.6)])
    expect("fb2-truncated.fb2", "any")

    # Сущности HTML, которых нет в XML, и незакрытые теги.
    body = ("<body><section><p>Кавычки &laquo;ёлочки&raquo;, тире &mdash; и &nbsp;пробел, &copy; 2024.</p>"
            "<p>Незакрытый <emphasis>курсив<p>и новый абзац</p>" + "".join(f"<p>{p}</p>" for p in text(4)) + "</section></body>")
    write("fb2-entities.fb2", fb2(body))
    expect("fb2-entities.fb2", contains="«ёлочки»")

    write("not-a-book.fb2", "<html><body><h1>404 Not Found</h1></body></html>")
    expect("not-a-book.fb2", "error")


# ---------------------------------------------------------------- EPUB

CONTAINER = """<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
<rootfiles><rootfile full-path="{opf}" media-type="application/oebps-package+xml"/></rootfiles></container>"""


def xhtml(body, title="Глава"):
    return f"""<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>{title}</title></head>
<body>{body}</body></html>"""


def chapter(i, n=10):
    return xhtml(f'<h1 id="c{i}">Глава {i}</h1>' + "".join(f"<p>{p}</p>" for p in text(n)))


def epub(name, files, spine, opf_dir="OEBPS", toc=None, nav=None, manifest_extra="", mimetype_first=True,
         mimetype_deflated=False, extra_files=None, version="2.0", metadata=None):
    """files: {путь внутри opf_dir: содержимое}; spine: список путей."""
    items = []
    for i, path in enumerate(files):
        media = "application/xhtml+xml"
        if path.endswith(".png"): media = "image/png"
        if path.endswith(".css"): media = "text/css"
        props = ' properties="nav"' if nav and path == nav else ""
        items.append(f'<item id="i{i}" href="{path}" media-type="{media}"{props}/>')
    if toc:
        items.append('<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>')
    ids = {path: f"i{i}" for i, path in enumerate(files)}
    refs = "".join(f'<itemref idref="{ids.get(p, "missing")}"/>' for p in spine)
    meta = metadata if metadata is not None else "<dc:title>Тестовый EPUB</dc:title><dc:creator>Иван Тестов</dc:creator><dc:language>ru</dc:language><dc:identifier id=\"uid\">urn:test</dc:identifier>"
    opf = f"""<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="{version}" unique-identifier="uid">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{meta}</metadata>
<manifest>{"".join(items)}{manifest_extra}</manifest>
<spine{' toc="ncx"' if toc else ''}>{refs}</spine></package>"""
    path = os.path.join(OUT, name)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        def mimetype():
            z.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip",
                       compress_type=zipfile.ZIP_DEFLATED if mimetype_deflated else zipfile.ZIP_STORED)
        if mimetype_first: mimetype()
        z.writestr("META-INF/container.xml", CONTAINER.format(opf=f"{opf_dir}/content.opf" if opf_dir else "content.opf"))
        prefix = f"{opf_dir}/" if opf_dir else ""
        z.writestr(prefix + "content.opf", opf)
        for rel, content in files.items():
            if content is None: continue  # в манифесте есть, в архиве нет
            z.writestr(prefix + rel, content)
        if toc: z.writestr(prefix + "toc.ncx", toc)
        for rel, content in (extra_files or {}).items():
            z.writestr(rel, content)
        if not mimetype_first: mimetype()


def ncx(points):
    def render(entries):
        out = ""
        for label, src, children in entries:
            out += f'<navPoint id="p{abs(hash(label)) % 10**6}"><navLabel><text>{label}</text></navLabel><content src="{src}"/>{render(children)}</navPoint>'
        return out
    return f"""<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><head/><docTitle><text>T</text></docTitle>
<navMap>{render(points)}</navMap></ncx>"""


def make_epub():
    files = {f"ch{i}.xhtml": chapter(i) for i in range(1, 4)}
    epub("epub-basic.epub", files, list(files), toc=ncx([(f"Глава {i}", f"ch{i}.xhtml", []) for i in range(1, 4)]))
    expect("epub-basic.epub", chapters=3)

    # EPUB 3: только nav.xhtml, без NCX; nav с относительными путями.
    nav = xhtml('<nav epub:type="toc"><ol>' + "".join(f'<li><a href="Text/ch{i}.xhtml#c{i}">Глава {i}</a></li>' for i in range(1, 4)) + "</ol></nav>")
    files3 = {"nav.xhtml": nav, **{f"Text/ch{i}.xhtml": chapter(i) for i in range(1, 4)}}
    epub("epub3-nav-only.epub", files3, [f"Text/ch{i}.xhtml" for i in range(1, 4)], nav="nav.xhtml", version="3.0")
    expect("epub3-nav-only.epub", chapters=3, toc=3)

    # Вложенное NCX «Часть → Глава», цель — id на <span>, в котором блоки
    # (так размечает royallib: <span id><div class="title1">…</div></span>).
    part = xhtml('<span id="part1"><div class="title1"><p>Часть I</p><p>Город любви</p></div>'
                 '<span><div class="epigraph"><p>Эпиграф части.</p><p class="text-author"><em>Автор</em></p></div></span></span>')
    files = {"part1.xhtml": part, **{f"ch{i}.xhtml": chapter(i) for i in range(1, 3)}}
    toc = ncx([("Часть I", "part1.xhtml#part1", [(f"Глава {i}", f"ch{i}.xhtml#c{i}", []) for i in range(1, 3)])])
    epub("epub-nested-toc-span-blocks.epub", files, list(files), toc=toc)
    expect("epub-nested-toc-span-blocks.epub", chapters=3, toc=3, contains="Эпиграф части.")

    # mimetype не первым и сжатым; OPF в корне архива.
    files = {f"ch{i}.xhtml": chapter(i) for i in range(1, 3)}
    epub("epub-mimetype-last.epub", files, list(files), opf_dir="", mimetype_first=False, mimetype_deflated=True)
    expect("epub-mimetype-last.epub", chapters=2)

    # В манифесте и spine есть файл, которого нет в архиве.
    files = {"ch1.xhtml": chapter(1), "ch2.xhtml": None, "ch3.xhtml": chapter(3)}
    epub("epub-missing-chapter.epub", files, list(files))
    # Главы нет — пропускаем её, остальные читаются.
    expect("epub-missing-chapter.epub", chapters=2)

    # Пути с пробелами, кириллицей и %-кодированием в href.
    files = {"Глава 1.xhtml": chapter(1), "part two.xhtml": chapter(2)}
    opf_files = {"%D0%93%D0%BB%D0%B0%D0%B2%D0%B0%201.xhtml": files["Глава 1.xhtml"], "part%20two.xhtml": files["part two.xhtml"]}
    # манифест с кодированными href, архив с «сырыми» именами
    epub("epub-encoded-paths.epub", {k: None for k in opf_files}, list(opf_files),
         extra_files={"OEBPS/Глава 1.xhtml": files["Глава 1.xhtml"], "OEBPS/part two.xhtml": files["part two.xhtml"]})
    expect("epub-encoded-paths.epub", chapters=2, contains="дождь не прекращался")

    # Регистр в href не совпадает с именем в архиве (Windows-конвертеры).
    epub("epub-case-mismatch.epub", {"Chapter1.xhtml": None}, ["Chapter1.xhtml"],
         extra_files={"OEBPS/chapter1.xhtml": chapter(1)})
    expect("epub-case-mismatch.epub", chapters=1, contains="дождь не прекращался")

    # HTML вместо XHTML: без объявления, верхний регистр, незакрытые теги, сущности.
    html = ("<HTML><HEAD><TITLE>Глава</TITLE></HEAD><BODY><H1>Глава 1</H1><P>Первый абзац &mdash; с тире"
            "<P>Второй абзац без закрытия<BR>с переводом строки<P>&laquo;Третий&raquo;&nbsp;абзац"
            "<p>Абзац с <b>жирным <i>курсивом</p><div><p>Вложенный <span>текст</div></BODY></HTML>")
    epub("epub-html-soup.epub", {"ch1.html": html}, ["ch1.html"])
    expect("epub-html-soup.epub", chapters=1, contains="«Третий»")

    # Настоящий DRM (Adobe ADEPT) — не открывается, но понятно почему.
    encryption = """<?xml version="1.0"?><encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
xmlns:enc="http://www.w3.org/2001/04/xmlenc#"><enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
<enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData></enc:EncryptedData></encryption>"""
    epub("epub-drm.epub", {"ch1.xhtml": chapter(1)}, ["ch1.xhtml"],
         extra_files={"META-INF/encryption.xml": encryption, "META-INF/rights.xml": "<rights/>"})
    expect("epub-drm.epub", "drm")

    # Обфускация шрифтов IDPF — это не DRM, книга читается.
    obfuscation = encryption.replace("http://www.w3.org/2001/04/xmlenc#aes128-cbc", "http://www.idpf.org/2008/embedding") \
                            .replace("OEBPS/ch1.xhtml", "OEBPS/font.otf")
    epub("epub-font-obfuscation.epub", {"ch1.xhtml": chapter(1)}, ["ch1.xhtml"],
         extra_files={"META-INF/encryption.xml": obfuscation, "OEBPS/font.otf": b"\x00" * 64})
    expect("epub-font-obfuscation.epub", chapters=1)

    # Картинки: обложка-страница без текста, картинка в тексте, битая ссылка.
    cover = xhtml('<div><img src="images/cover.png" alt="Обложка"/></div>')
    body = xhtml('<p>До картинки.</p><p><img src="images/cover.png"/></p><p><img src="images/missing.png"/></p>'
                 + "".join(f"<p>{p}</p>" for p in text(4)))
    epub("epub-images.epub", {"cover.xhtml": cover, "ch1.xhtml": body, "images/cover.png": PNG},
         ["cover.xhtml", "ch1.xhtml"])
    expect("epub-images.epub", "warn", ["картинки"])

    # Абзац длиннее нескольких страниц, таблица, код, глубоко вложенные списки.
    long_paragraph = " ".join(PARAGRAPHS * 120)
    nested = "<ul>" + "<li>Уровень<ul>" * 12 + "<li>дно</li>" + "</ul></li>" * 12 + "</ul>"
    body = xhtml(f"<p>{long_paragraph}</p><table><tr><td>Ячейка 1</td><td>Ячейка 2</td></tr></table>"
                 f"<pre>let x = 1\n    indented()\n</pre>{nested}")
    epub("epub-layout-stress.epub", {"ch1.xhtml": body}, ["ch1.xhtml"])
    expect("epub-layout-stress.epub", chapters=1, minPages=5)

    # Ссылки: сноска EPUB 3 в aside, ссылка на якорь в другой главе, ссылка в никуда.
    ch1 = xhtml('<p>Слово<a epub:type="noteref" href="#n1">1</a>, <a href="ch2.xhtml#target">дальше</a>, '
                '<a href="nowhere.xhtml#x">в никуда</a>.</p><aside epub:type="footnote" id="n1"><p>Сноска.</p></aside>'
                + "".join(f"<p>{p}</p>" for p in text(4)))
    ch2 = xhtml('<p>Начало.</p><p id="target">Цель ссылки.</p>' + "".join(f"<p>{p}</p>" for p in text(4)))
    epub("epub-links.epub", {"ch1.xhtml": ch1, "ch2.xhtml": ch2}, ["ch1.xhtml", "ch2.xhtml"])
    expect("epub-links.epub", "warn", ["ссылки"])

    # Абзацы через <br><br> в одном <div> (ficbook и самодельные экспортёры).
    body = xhtml("<div>" + "<br/><br/>".join(text(20)) + "</div>")
    epub("epub-br-paragraphs.epub", {"ch1.xhtml": body}, ["ch1.xhtml"])
    expect("epub-br-paragraphs.epub", chapters=1, minParagraphs=15)

    # Пустые главы между настоящими и пустые метаданные.
    files = {"empty.xhtml": xhtml(""), "ch1.xhtml": chapter(1), "blank.xhtml": xhtml("<p> </p><p>&nbsp;</p>")}
    epub("epub-empty-chapters.epub", files, list(files), metadata="<dc:identifier id=\"uid\">x</dc:identifier>")
    expect("epub-empty-chapters.epub", "warn", ["нет названия"])

    # Фиксированная вёрстка EPUB 3: страницы-макеты с viewport, картинка и текст
    # абсолютными координатами, развороты.
    def fxl_page(n):
        return f"""<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Стр. {n}</title>
<meta name="viewport" content="width=600, height=800"/>
<style>body{{margin:0;width:600px;height:800px;background:#fdf6e3}} img{{position:absolute;left:50px;top:60px;width:500px}}
p{{position:absolute;left:60px;top:620px;width:480px;font-size:28px}}</style></head>
<body><img src="images/pic.png" alt=""/><p>Страница {n}: жил-был кот.</p></body></html>"""
    pages = {f"p{n}.xhtml": fxl_page(n) for n in range(1, 4)}
    pages["images/pic.png"] = PNG
    meta = ('<dc:title>Книжка-картинка</dc:title><dc:language>ru</dc:language><dc:identifier id="uid">fxl</dc:identifier>'
            '<meta property="rendition:layout">pre-paginated</meta><meta property="rendition:spread">landscape</meta>')
    epub("epub-fixed-layout.epub", pages, [f"p{n}.xhtml" for n in range(1, 4)], version="3.0", metadata=meta)
    expect("epub-fixed-layout.epub", fixed=True, chapters=3)

    # Фиксированная вёрстка «по-эппловски»: EPUB 2 с файлом настроек iBooks.
    options = """<?xml version="1.0"?><display_options><platform name="*">
<option name="fixed-layout">true</option></platform></display_options>"""
    epub("epub-fixed-apple.epub", {"p1.xhtml": fxl_page(1)}, ["p1.xhtml"],
         extra_files={"META-INF/com.apple.ibooks.display-options.xml": options})
    expect("epub-fixed-apple.epub", fixed=True, chapters=1)

    # ZIP, но не EPUB.
    with zipfile.ZipFile(os.path.join(OUT, "not-an-epub.epub"), "w") as z:
        z.writestr("readme.txt", "просто архив")
    expect("not-an-epub.epub", "error")


def make_math():
    """Формулы MathML (ADR-073): в строке и выключные, префикс m:, TeX в аннотации и
    alttext, дроби, индексы, пределы, корни, скобки и матрица, незнакомый элемент
    и битая разметка, которая не должна ронять разбор."""
    inline = ('<p>Пусть <math><mi>x</mi><mo>+</mo><msup><mi>y</mi><mn>2</mn></msup></math> — сумма, '
              'а <math alttext="a_i"><msub><mi>a</mi><mi>i</mi></msub></math> — член ряда.</p>')
    display = ('<p>Дробь выключной формулой:</p>'
               '<m:math xmlns:m="http://www.w3.org/1998/Math/MathML" display="block"><m:semantics><m:mrow>'
               '<m:mfrac><m:mrow><m:mi>a</m:mi><m:mo>+</m:mo><m:mi>b</m:mi></m:mrow><m:mn>2</m:mn></m:mfrac>'
               '<m:mo>≥</m:mo><m:msqrt><m:mi>a</m:mi><m:mi>b</m:mi></m:msqrt></m:mrow>'
               '<m:annotation encoding="application/x-tex">\\frac{a+b}{2} \\geq \\sqrt{ab}</m:annotation>'
               '</m:semantics></m:math>'
               '<p>где <math><mi>a</mi><mo>,</mo><mi>b</mi><mo>&gt;</mo><mn>0</mn></math>.</p>')
    limits = ('<p><math display="block"><munderover><mo>∑</mo><mrow><mi>i</mi><mo>=</mo><mn>1</mn></mrow><mi>n</mi></munderover>'
              '<mi>i</mi><mo>=</mo><mfrac><mrow><mi>n</mi><mo>(</mo><mi>n</mi><mo>+</mo><mn>1</mn><mo>)</mo></mrow><mn>2</mn></mfrac></math></p>'
              '<p><math display="block"><msubsup><mo>∫</mo><mn>0</mn><mn>1</mn></msubsup><msup><mi>x</mi><mn>2</mn></msup>'
              '<mi>d</mi><mi>x</mi><mo>=</mo><mroot><mn>8</mn><mn>3</mn></mroot><mo>/</mo><mn>6</mn></math></p>'
              '<p>Предел <math><munder><mo movablelimits="true">lim</mo><mrow><mi>n</mi><mo>→</mo><mi>∞</mi></mrow></munder>'
              '<mfrac><mn>1</mn><mi>n</mi></mfrac><mo>=</mo><mn>0</mn></math> стоит в строке.</p>')
    matrix = ('<p><math display="block"><mi>A</mi><mo>=</mo><mfenced open="[" close="]"><mtable>'
              '<mtr><mtd><mn>1</mn></mtd><mtd><mn>0</mn></mtd></mtr><mtr><mtd><mn>0</mn></mtd><mtd><mn>1</mn></mtd></mtr>'
              '</mtable></mfenced><mo>,</mo><mrow><mo>(</mo><mfrac linethickness="0"><mi>n</mi><mi>k</mi></mfrac><mo>)</mo></mrow>'
              '<mo>,</mo><mstyle mathvariant="double-struck"><mi>R</mi></mstyle><mo>,</mo>'
              '<mover accent="true"><mi>v</mi><mo>→</mo></mover></math></p>')
    junk = ('<p>Незнакомое: <math><mfoo><mi>q</mi><mn>7</mn></mfoo></math>; битое: '
            '<math><mfrac><mi>z</mi></mfrac><msup><mi>w</mi></math> и пустое <math></math> — конец.</p>')
    body = '<h1 id="m1">Формулы</h1>' + inline + display + limits + matrix + junk
    epub("epub-mathml.epub", {"ch1.xhtml": xhtml(body)}, ["ch1.xhtml"])
    expect("epub-mathml.epub", chapters=1, contains="\\frac{a+b}{2}")


BOOKS = {"epub-mathml.epub": make_math}


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    if len(sys.argv) > 2 and sys.argv[1] == "--only":
        # Одна книга: остальные файлы (и их время в ZIP) не трогаем, ожидания дописываем.
        path = os.path.join(OUT, "expected.json")
        with open(path, encoding="utf-8") as f:
            EXPECTED.update(json.load(f))
        for name in sys.argv[2:]:
            BOOKS[name]()
        with open(path, "w", encoding="utf-8") as f:
            json.dump(EXPECTED, f, ensure_ascii=False, indent=1, sort_keys=True)
        sys.exit(0)
    for name in os.listdir(OUT):
        os.remove(os.path.join(OUT, name))
    make_fb2()
    make_epub()
    make_math()
    with open(os.path.join(OUT, "expected.json"), "w", encoding="utf-8") as f:
        json.dump(EXPECTED, f, ensure_ascii=False, indent=1, sort_keys=True)
    total = sum(os.path.getsize(os.path.join(OUT, n)) for n in os.listdir(OUT))
    print(f"{len(EXPECTED)} книг, {total // 1024} КБ → {os.path.relpath(OUT, ROOT)}")
