#!/usr/bin/env bash
# Замер на симуляторе: Release-сборка сама открывает книгу, листает её, а
# сигнпосты (Trace в MBookDomain) собираются системным логом и сводятся
# в таблицу против бюджетов ARCHITECTURE §4.6.
#
#   scripts/profile.sh "Heart" [страниц] [--cold] [--sample] [--transition slide]
#
#   --cold    стереть кэш пагинации перед запуском (открытие «с нуля»)
#   --sample  снять `sample` процесса во время листания (горячие функции)
#   --transition X  анимация на время замера: slide, cover, curl, fade, none
#
# Книга должна уже лежать в библиотеке симулятора. Симулятор — `SIMULATOR`
# (имя или UDID, по умолчанию первый запущенный). Абсолютные миллисекунды
# с процессора Mac, не с телефона: сравнивать прогоны между собой, а не с бюджетом
# напрямую.
set -euo pipefail

QUERY="${1:?часть названия книги}"
TURNS="${2:-60}"
COLD=0; SAMPLE=0; TRANSITION=""
ARGS=("$@")
for i in "${!ARGS[@]}"; do
  case "${ARGS[$i]}" in
    --cold) COLD=1 ;;
    --sample) SAMPLE=1 ;;
    --transition) TRANSITION="${ARGS[$((i + 1))]:-}" ;;
  esac
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE=com.maxchesnikov.mbook
DEVICE="${SIMULATOR:-$(xcrun simctl list devices booted | grep -oE '[0-9A-F-]{36}' | head -1)}"
OUT="${PROFILE_OUT:-$ROOT/build/profile}"
mkdir -p "$OUT"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$OUT/$STAMP.ndjson"

echo "▸ Release-сборка для $DEVICE"
xcodebuild -project "$ROOT/MBook.xcodeproj" -scheme MBook -configuration Release \
  -destination "platform=iOS Simulator,id=$DEVICE" -derivedDataPath "$ROOT/build/DerivedData" \
  build -quiet
APP="$ROOT/build/DerivedData/Build/Products/Release-iphonesimulator/MBook.app"

xcrun simctl terminate "$DEVICE" "$BUNDLE" 2>/dev/null || true
xcrun simctl install "$DEVICE" "$APP"
if [ "$COLD" = 1 ]; then
  DATA="$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)"
  rm -rf "$DATA/Library/Caches/pagination"
  echo "▸ кэш пагинации стёрт"
fi

xcrun simctl spawn "$DEVICE" log stream --signpost --style ndjson \
  --predicate "subsystem == \"$BUNDLE\"" > "$LOG" 2>/dev/null &
STREAM=$!
trap 'kill $STREAM 2>/dev/null || true' EXIT
sleep 2

echo "▸ замер: «$QUERY», $TURNS страниц"
PID="$(xcrun simctl launch "$DEVICE" "$BUNDLE" -benchmark "$QUERY" -benchmarkTurns "$TURNS" \
  ${TRANSITION:+-benchmarkTransition "$TRANSITION"} | awk '{print $NF}')"
if [ "$SAMPLE" = 1 ]; then
  sleep 4
  sample "$PID" 8 -file "$OUT/$STAMP.sample.txt" >/dev/null 2>&1 || true
  echo "▸ sample: $OUT/$STAMP.sample.txt"
fi
for _ in $(seq 1 $((TURNS + 60))); do
  grep -q '"signpostName":"Замер окончен"' "$LOG" && break
  sleep 1
done
sleep 1
kill $STREAM 2>/dev/null || true

echo
python3 "$ROOT/scripts/signposts.py" "$LOG"
echo
echo "лог: $LOG"
