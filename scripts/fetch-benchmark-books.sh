#!/usr/bin/env bash
# Книги для замера бюджетов ARCHITECTURE §4.6 (ADR-061). В репозиторий не кладутся:
# скачиваются в build/bench/ и собираются в одну книгу.
#
#   scripts/fetch-benchmark-books.sh [папка]      (по умолчанию build/bench)
#
# «Война и мир» — общественное достояние. az.lib.ru отдаёт русский текст по томам
# (ПСС, тт. 9–12, проект «Весь Толстой в один клик») четырьмя FB2 без вложенности
# и со сносками простыми цифрами после слова. Скрипт склеивает их в один FB2, как
# роман выглядит в обычных библиотеках: том → часть → глава (~360 глав), эпилог,
# комментарии редакции в конце, сноски — настоящие ссылки в тело `notes` (переводы
# французских реплик). Итог: war-and-peace.fb2, ~3,6 млн знаков, ~7 МБ с картинкой.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/build/bench}"
mkdir -p "$OUT/src"
BASE="http://az.lib.ru/t/tolstoj_lew_nikolaewich"

for part in 0040 0050 0060 0070; do
  file="$OUT/src/text_$part.fb2"
  [ -s "$file" ] && continue
  echo "▸ том $part"
  curl -fsSL --retry 3 --max-time 300 -o "$OUT/src/text_$part.zip" \
    "$BASE/tolstoj_lew_nikolaewich-text_$part.fb2.zip"
  unzip -p "$OUT/src/text_$part.zip" '*.fb2' > "$file"
  rm -f "$OUT/src/text_$part.zip"
done

python3 - "$OUT/src" "$OUT/war-and-peace.fb2" <<'PY'
import re, sys, pathlib

src, target = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
ROMAN = re.compile(r"^[IVXLC]+\.?$")
VOLUMES = ["ПЕРВЫЙ", "ВТОРОЙ", "ТРЕТИЙ", "ЧЕТВЕРТЫЙ"]

def sections(text):
    body = text[text.index("<body>"):text.rindex("</body>")]
    return re.findall(r"<section[^>]*>(.*?)</section>", body, re.S)

def title_of(section):
    m = re.search(r"<title>(.*?)</title>", section, re.S)
    return " ".join(re.sub(r"<[^>]+>", " ", m.group(1)).split()) if m else ""

def link_notes(chunks, numbers):
    """Цифры сноски сразу после слова или знака («tout.7») — ссылки в notes.
    Номера идут подряд, поэтому следующий номер ищем после предыдущего и только
    в тексте, не в тегах; номер, которого в тексте нет, пропускаем."""
    # В третьем томе номер сноски открывает ссылку на tolstoy.ru: ссылку снимаем.
    chunks = [re.sub(r"<a [^>]*>(\d+.*?)</a>", r"\1", chunk, flags=re.S) for chunk in chunks]
    tokens = [re.split(r"(<[^>]+>)", chunk) for chunk in chunks]
    texts = [(c, i) for c, parts in enumerate(tokens) for i, part in enumerate(parts) if not part.startswith("<")]
    edits, linked, cursor = {}, [], (0, 0)
    for number in numbers:
        pattern = re.compile(r"(?<=[^\s\d>;&#-])%d(?!\d)" % number)
        for k in range(cursor[0], len(texts)):
            c, i = texts[k]
            m = pattern.search(tokens[c][i], cursor[1] if k == cursor[0] else 0)
            if m:
                edits.setdefault((c, i), []).append((m.start(), m.end(), number))
                linked.append(number)
                cursor = (k, m.end())
                break
    for (c, i), spans in edits.items():
        part, out, pos = tokens[c][i], [], 0
        for start, end, number in spans:
            out += [part[pos:start], '<a l:href="#n%d" type="note">%d</a>' % (number, number)]
            pos = end
        tokens[c][i] = "".join(out) + part[pos:]
    return ["".join(parts) for parts in tokens], linked

def notes_of(section):
    notes, current = {}, None
    for p in re.findall(r"<p>(.*?)</p>", section, re.S):
        p = re.sub(r"^(\s*)<strong>(\d+)</strong>", r"\1\2", p)  # четвёртый том
        m = re.match(r"\s*(\d+)(?:\s+(.*))?$", p, re.S)
        if m and (current is None or int(m.group(1)) == current + 1):
            current = int(m.group(1))
            notes[current] = [(m.group(2) or "").strip()]
        elif current is not None and p.strip():
            notes[current].append(p.strip())
    return notes

book, notes_xml, binaries, preface, appendix = [], [], [], None, []
for volume, name in enumerate(["text_0040", "text_0050", "text_0060", "text_0070"], start=1):
    text = (src / f"{name}.fb2").read_text(encoding="utf-8")
    binaries += re.findall(r"<binary.*?</binary>", text, re.S)
    novel, extra, notes = [], [], {}
    started = finished = False
    for section in sections(text):
        title = title_of(section)
        if title == "Примечания":
            notes = notes_of(section)
        elif title.startswith("Предисловие к электронному"):
            preface = preface or section
        elif title.startswith("ТОМ ") and title[4:] in VOLUMES and not started:
            started = True
        elif not started:
            continue  # титул тома: автор, название, выходные данные
        elif finished or (title.startswith("ТОМ ") and title[4:] in VOLUMES):
            finished = True
            extra.append(section)
        else:
            novel.append((title, section))
    chunks, linked = link_notes([s for _, s in novel] + extra, sorted(notes))
    novel = [(t, c) for (t, _), c in zip(novel, chunks[:len(novel)])]
    appendix += chunks[len(novel):]
    for number in linked:
        paragraphs = "".join(f"<p>{p}</p>" for p in notes[number] if p)
        notes_xml.append(f'<section id="n{number}"><title><p>{number}</p></title>{paragraphs}</section>')
    print(f"том {volume}: {len(novel)} секций, сносок {len(notes)}, связано {len(linked)}", file=sys.stderr)

    # Том → (эпилог →) часть → глава. Заголовки частей и эпилога — пустые секции-метки.
    out = [f'<section id="t{volume}"><title><p>Том {VOLUMES[volume - 1].lower()}</p></title>']
    open_part = in_epilogue = False
    part = chapter = 0
    for title, section in novel:
        if title.startswith("ЭПИЛОГ"):
            if open_part: out.append("</section>")
            out.append(f'<section id="t{volume}e"><title><p>Эпилог</p></title>')
            open_part, in_epilogue = False, True
        elif title.startswith("ЧАСТЬ"):
            if open_part: out.append("</section>")
            part += 1
            label = title.rstrip(".").capitalize()
            out.append(f'<section id="t{volume}p{part}"><title><p>{label}</p></title>')
            open_part = True
        else:
            chapter += 1
            body = re.sub(r"<title>.*?</title>", "", section, count=1, flags=re.S)
            label = title.rstrip(".") if ROMAN.match(title) else title
            out.append(f'<section id="t{volume}c{chapter}"><title><p>{label}</p></title>{body}</section>')
    if open_part: out.append("</section>")
    if in_epilogue: out.append("</section>")
    out.append("</section>")
    book.append("".join(out))

appendix_xml = "".join(f'<section id="a{i}">{s}</section>' for i, s in enumerate(appendix, 1))
xml = f"""<?xml version="1.0" encoding="utf-8"?>
<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink" xmlns:xlink="http://www.w3.org/1999/xlink">
<description><title-info><genre>prose_rus_classic</genre>
<author><first-name>Лев</first-name><middle-name>Николаевич</middle-name><last-name>Толстой</last-name></author>
<book-title>Война и мир</book-title><lang>ru</lang></title-info>
<document-info><author><nickname>MBook bench</nickname></author><src-url>{"http://az.lib.ru/t/tolstoj_lew_nikolaewich/"}</src-url>
<id>mbook-bench-war-and-peace</id><version>1.0</version></document-info></description>
<body><title><p>Лев Толстой</p><p>Война и мир</p></title>
<section id="preface">{preface or ""}</section>
{"".join(book)}
<section id="appendix"><title><p>Комментарии и приложения</p></title>{appendix_xml}</section>
</body>
<body name="notes"><title><p>Примечания</p></title>{"".join(notes_xml)}</body>
{"".join(binaries)}
</FictionBook>
"""
target.write_text(xml, encoding="utf-8")
print(f"▸ {target}: {len(xml.encode()) / 1_048_576:.1f} МБ, "
      f"{len(re.sub(r'<[^>]+>', '', xml)):,} знаков".replace(",", " "), file=sys.stderr)
PY
