SIMULATOR ?= iPhone 17
SCHEME ?= MBook

.PHONY: project build test run mac mac-run lint strings clean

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

mac-run: mac
	open build/DerivedData/Build/Products/Debug/MBook.app

strings: project
	./scripts/strings.sh

lint:
	swift format lint --recursive --strict Packages/MBookKit/Sources App || true

clean:
	rm -rf build MBook.xcodeproj Packages/MBookKit/.build
