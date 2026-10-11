SIMULATOR ?= iPhone 17
SCHEME ?= MBook
WATCH_SIMULATOR ?= Apple Watch Series 11 (46mm)

.PHONY: project build test run mac mac-run watch lint strings bench clean

project:
	xcodegen generate

build: project
	xcodebuild -project MBook.xcodeproj -scheme $(SCHEME) \
		-destination 'platform=iOS Simulator,name=$(SIMULATOR)' \
		-derivedDataPath build/DerivedData build | tail -5

test:
	cd Packages/MBookKit && swift test

run: build
	xcrun simctl boot "$(SIMULATOR)" 2>/dev/null || true
	xcrun simctl install booted build/DerivedData/Build/Products/Debug-iphonesimulator/MBook.app
	xcrun simctl launch booted com.maxchesnikov.mbook

mac: project
	xcodebuild -project MBook.xcodeproj -scheme MBookMac -destination 'platform=macOS' \
		-derivedDataPath build/DerivedData build | tail -5

# Приложение для часов и его виджеты — отдельно, под симулятор часов (ADR-093).
# В make build оно собирается и так: вложено в приложение iPhone.
# Симулятор — по id: имена часов повторяются в разных версиях watchOS, и xcodebuild
# по имени их не различает; берётся последняя версия.
watch: project
	id=$$(xcrun simctl list devices available | grep -F "$(WATCH_SIMULATOR) (" | tail -1 | grep -oE '[0-9A-F-]{36}'); \
	xcodebuild -project MBook.xcodeproj -scheme MBookWatch -destination "id=$$id" \
		-derivedDataPath build/DerivedData build | tail -5

mac-run: mac
	open build/DerivedData/Build/Products/Debug/MBook.app

strings: project
	./scripts/strings.sh

# Замер бюджетов ARCHITECTURE §4.6 на «Войне и мире» (ADR-061): Release-сборка mbook-dump,
# книга скачивается в build/bench при первом запуске. BENCH_BOOK — другая книга.
BENCH_BOOK ?= build/bench/war-and-peace.fb2
BENCH_RUNS ?= 5

bench:
	@[ -f "$(BENCH_BOOK)" ] || ./scripts/fetch-benchmark-books.sh
	cd Packages/MBookKit && swift build -c release --product mbook-dump -q
	Packages/MBookKit/.build/release/mbook-dump --bench "$(BENCH_BOOK)" --runs $(BENCH_RUNS)

lint:
	swift format lint --recursive --strict Packages/MBookKit/Sources App || true

clean:
	rm -rf build MBook.xcodeproj Packages/MBookKit/.build
