.PHONY: build app debug-app run test clean

build:
	swift build

app:
	./scripts/build-app.sh

debug-app:
	CONFIG=debug ./scripts/build-app.sh

run: app
	open "build/Peek VNC.app"

test:
	swift test

clean:
	rm -rf .build build
