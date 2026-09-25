#!/bin/sh
# Строки интерфейса: собрать iOS и Mac с извлечением строк, досинхронизировать
# каталог App/Resources/Localizable.xcstrings и показать, что осталось без перевода.
# Переводы добавляются в каталог (в Xcode или правкой JSON), код — только русский.
set -e
cd "$(dirname "$0")/.."
DD=build/StringsDD
xcodebuild -project MBook.xcodeproj -scheme MBook -destination 'platform=iOS Simulator,name=iPhone 17' \
    -derivedDataPath "$DD" SWIFT_EMIT_LOC_STRINGS=YES build | tail -1
xcodebuild -project MBook.xcodeproj -scheme MBookMac -destination 'platform=macOS' \
    -derivedDataPath "$DD" SWIFT_EMIT_LOC_STRINGS=YES build | tail -1
# Утилиты разработчика (mbook-dump, проверка корпуса) не переводим.
find "$DD" -name '*.stringsdata' ! -path '*mbook-dump*' ! -path '*MBookCheck*' -print0 \
    | xargs -0 xcrun xcstringstool sync App/Resources/Localizable.xcstrings --stringsdata
python3 - <<'PY'
import json
catalog = json.load(open("App/Resources/Localizable.xcstrings"))
missing = [key for key, entry in catalog["strings"].items()
           if key and "en" not in entry.get("localizations", {}) and entry.get("extractionState") != "stale"]
stale = [key for key, entry in catalog["strings"].items() if entry.get("extractionState") == "stale"]
print(f"без английского перевода: {len(missing)}")
for key in sorted(missing):
    print("  ", json.dumps(key, ensure_ascii=False))
if stale:
    print(f"устаревших (в коде больше нет): {len(stale)}")
PY
