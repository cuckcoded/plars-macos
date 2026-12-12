# Plars for macOS. `make app` builds dist/Plars.app; `make test` runs the tests.

core:
	cd core && cargo build --release

build: core
	swift build -c release

test: core
	swift test

app:
	./scripts/bundle.sh

run: app
	open dist/Plars.app

install: app
	rm -rf /Applications/Plars.app
	cp -R dist/Plars.app /Applications/

clean:
	rm -rf .build dist
	cd core && cargo clean

.PHONY: core build test app run install clean
