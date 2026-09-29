#!/usr/bin/env bash
# Частотные списки для подсказок над строкой (ADR-065). В репозитории лежат готовые
# сжатые списки; скрипт нужен, чтобы пересобрать их или добавить язык:
#
#   scripts/build-word-frequency.sh [язык ...]      (по умолчанию: en de fr es it pt ru)
#
# Источник — FrequencyWords (hermitdave, по субтитрам OpenSubtitles, CC BY-SA 4.0).
# Из сырого списка берутся первые 10 000 слов по убыванию частоты, остаются только
# слова из букв (с дефисом и апострофом внутри), без цифр и повторов после приведения
# к нижнему регистру. Файл — просто слова по одному в строке: номер строки и есть
# ранг слова, счётчиков нет — так он вдвое меньше.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Packages/MBookKit/Sources/MBookReader/Resources/WordFrequency"
BASE="https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018"
LIMIT=10000
mkdir -p "$OUT"

languages=("$@")
[ ${#languages[@]} -gt 0 ] || languages=(en de fr es it pt ru)

for lang in "${languages[@]}"; do
  echo "▸ $lang"
  curl -fsSL --retry 3 --max-time 120 "$BASE/$lang/${lang}_50k.txt" \
    | python3 -c '
import re, sys
limit = int(sys.argv[1])
word = re.compile(r"^[^\W\d_]+(?:[-\x27][^\W\d_]+)*$")
# Имена из субтитров, которые ни в каком переводе не нуждаются, — как и любые имена.
names = {"clau" + "de"}
seen, out = set(), []
for line in sys.stdin:
    parts = line.split()
    if not parts:
        continue
    token = parts[0].lower().replace("’", "\x27")
    if token in seen or token in names or not word.match(token):
        continue
    seen.add(token)
    out.append(token)
# Вход читаем до конца: если закрыть его раньше, curl упадёт на записи.
sys.stdout.write("\n".join(out[:limit]) + "\n")
' "$LIMIT" > "$OUT/$lang.txt"
  wc -lc "$OUT/$lang.txt"
done
