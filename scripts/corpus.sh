#!/usr/bin/env bash
# Прогон корпуса книг: каждая книга — отдельный процесс `mbook-dump --check`
# с тайм-аутом, чтобы падение или зависание на одной не останавливало прогон.
#
#   scripts/corpus.sh [папка|список.txt]…      (по умолчанию — список из $CORPUS)
#
# Итог: build/corpus/<время>.jsonl (строка на книгу) и сводка — что не открылось,
# что нарушает инварианты вёрстки, какие потери встречаются чаще всего.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TIMEOUT="${CORPUS_TIMEOUT:-120}"
OUT="$ROOT/build/corpus"
mkdir -p "$OUT"
LIST="$(mktemp)"
trap 'rm -f "$LIST"' EXIT

for source in "${@:-${CORPUS:?укажите папку или список книг}}"; do
  if [ -d "$source" ]; then
    find "$source" -type f \( -iname '*.epub' -o -iname '*.fb2' -o -iname '*.fb2.zip' -o -iname '*.fbz' \) >> "$LIST"
  else
    cat "$source" >> "$LIST"
  fi
done
TOTAL="$(wc -l < "$LIST" | tr -d ' ')"

echo "▸ сборка mbook-dump"
(cd "$ROOT/Packages/MBookKit" && swift build -c release --product mbook-dump -q)
DUMP="$ROOT/Packages/MBookKit/.build/release/mbook-dump"
REPORT="$OUT/$(date +%Y%m%d-%H%M%S).jsonl"

echo "▸ $TOTAL книг, тайм-аут $TIMEOUT с"
N=0
while IFS= read -r book; do
  N=$((N + 1))
  printf '\r  %d/%d' "$N" "$TOTAL" >&2
  set +e
  line="$(perl -e 'alarm shift; exec @ARGV' "$TIMEOUT" "$DUMP" --check "$book" 2>/dev/null | tail -1)"
  code=$?
  set -e
  if [ $code -ne 0 ] || [ -z "$line" ]; then
    status=crash; [ $code -eq 142 ] && status=timeout
    python3 -c 'import json,sys; print(json.dumps({"file": sys.argv[1].rsplit("/",1)[-1], "status": sys.argv[2], "error": "код выхода " + sys.argv[3]}, ensure_ascii=False))' \
      "$book" "$status" "$code" >> "$REPORT"
  else
    echo "$line" >> "$REPORT"
  fi
done < "$LIST"
echo >&2

python3 - "$REPORT" <<'PY'
import json, sys, collections
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
by = collections.Counter(r["status"] for r in rows)
print("\nИтог:", ", ".join(f"{k} {v}" for k, v in sorted(by.items())), f"(всего {len(rows)})")

def show(title, status, key):
    items = [r for r in rows if r["status"] in status]
    if not items: return
    print(f"\n{title}:")
    for r in items:
        print(f"  {r['file'][:60]:<60}  {r.get(key) or '; '.join(r.get('failures') or [])}")

show("Не открылись / упали", {"error", "crash", "timeout"}, "error")
show("Нарушены инварианты вёрстки", {"fail"}, "failures")
print(f"\nDRM: {by.get('drm', 0)}")

warn = collections.Counter()
examples = {}
for r in rows:
    for w in r.get("warnings", []):
        kind = w.split(":")[0]
        warn[kind] += 1
        examples.setdefault(kind, (r["file"], w))
if warn:
    print("\nПредупреждения (книг):")
    for kind, count in warn.most_common():
        file, text = examples[kind]
        print(f"  {count:4d}  {kind:<34} напр. {file[:40]} — {text}")

ok = [r for r in rows if r.get("totalMs")]
if ok:
    print("\nСамые долгие:")
    for r in sorted(ok, key=lambda r: -r["totalMs"])[:5]:
        print(f"  {r['totalMs']/1000:6.1f} с  открытие {r['openMs']:5.0f} мс  глава ≤{r['slowestChapterMs']:5.0f} мс  {r['sizeKB']:6d} КБ  {r['file'][:50]}")
    print(f"\nОткрытие: медиана {sorted(r['openMs'] for r in ok)[len(ok)//2]:.0f} мс, макс {max(r['openMs'] for r in ok):.0f} мс")
print(f"\nотчёт: {sys.argv[1]}")
PY
