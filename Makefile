.PHONY: build run golib sdlib clean app install icons test test-logic test-e2e test-fixtures golib-sync \
        core-test slow-video-test golib-test golib-linux golib-linux-test web-build web-all web-run web-test android-aar android-debug android-test

BIN_DIR = $(shell swift build --show-bin-path)
APP_BUNDLE = build/ImageThat.app

# Code-signing identity for the .app. The keychain ties "Always Allow" to the
# app's signature: an ad-hoc signature ("-") changes with every build, so the
# login-keychain password prompt comes back after each rebuild. A stable
# identity keeps the same designated requirement across builds. Uses a
# self-signed "ImageThat Local" code-signing certificate when the keychain has
# one (see README, "Stop the keychain prompt"), else signs ad hoc.
# Override with: make app SIGN_IDENTITY="Apple Development: ..."
SIGN_IDENTITY ?= $(if $(shell security find-identity -v -p codesigning 2>/dev/null | grep '"ImageThat Local"'),ImageThat Local,-)

# Build everything
build: golib
	swift build

# Create .app bundle and launch it
# Usage: make run [FOLDER=/path/to/folder]
run: app
ifdef FOLDER
	open -n $(APP_BUNDLE) --args "$(FOLDER)"
else
	open $(APP_BUNDLE)
endif

# Build the .app bundle
app: build
	mkdir -p $(APP_BUNDLE)/Contents/MacOS
	mkdir -p $(APP_BUNDLE)/Contents/Frameworks
	cp $(BIN_DIR)/ImageThat $(APP_BUNDLE)/Contents/MacOS/
	cp build/libgocryptfs.dylib $(APP_BUNDLE)/Contents/Frameworks/
	install_name_tool -change libgocryptfs.dylib @executable_path/../Frameworks/libgocryptfs.dylib $(APP_BUNDLE)/Contents/MacOS/ImageThat
	@if [ "$(SIGN_IDENTITY)" = "-" ]; then echo "note: signing ad hoc; the keychain will ask for your login password again after each rebuild (see SIGN_IDENTITY in the Makefile)"; fi
	codesign --force --sign "$(SIGN_IDENTITY)" $(APP_BUNDLE)/Contents/Frameworks/libgocryptfs.dylib
	@# AI editing is optional: the app includes it only if `make sdlib` was run.
	@rm -f $(APP_BUNDLE)/Contents/Frameworks/libstable-diffusion.dylib
	@if [ -f build/libstable-diffusion.dylib ]; then \
		cp build/libstable-diffusion.dylib $(APP_BUNDLE)/Contents/Frameworks/ && \
		codesign --force --sign "$(SIGN_IDENTITY)" $(APP_BUNDLE)/Contents/Frameworks/libstable-diffusion.dylib && \
		echo "AI editing included"; \
	else echo "note: AI editing not included (run 'make sdlib' first to include it)"; fi
	codesign --force --sign "$(SIGN_IDENTITY)" $(APP_BUNDLE)/Contents/MacOS/ImageThat
	mkdir -p $(APP_BUNDLE)/Contents/Resources
	cp ImageThat/Resources/AppIcon.icns $(APP_BUNDLE)/Contents/Resources/
	cp ImageThat/Resources/Info.plist $(APP_BUNDLE)/Contents/Info.plist
	codesign --force --sign "$(SIGN_IDENTITY)" $(APP_BUNDLE)

# Build stable-diffusion.cpp, which runs the optional AI photo edits, as
# build/libstable-diffusion.dylib. Needs cmake and takes a while; nothing else
# depends on it, and the app loads it only if it is there.
sdlib:
	Scripts/build-sdlib.sh

# Build the app and install it to /Applications (see Scripts/install-mac.sh
# for --user / --to / --open). Usage: make install [INSTALL_ARGS=--user]
install:
	Scripts/install-mac.sh $(INSTALL_ARGS)

# Regenerate every app icon (Mac, Android, web) from Scripts/make-icons.swift
icons:
	swift Scripts/make-icons.swift

# Copy the gocryptfs internal/ packages into core/. Required once after
# cloning, and again whenever the pinned gocryptfs version changes.
golib-sync:
	$(MAKE) -C core sync

# core/internal/gocryptfs is generated, so make the build depend on it existing
# rather than failing with a confusing "no required module provides package".
core/internal/gocryptfs:
	$(MAKE) -C core sync

# --- Go core ---------------------------------------------------------------
# core/ is the Go module shared by the macOS app (through gocryptfs-lib, a cgo
# shim), the Android app (through gomobile) and the webserver.

# Large video in a vault behind a slow link: a 256 MB synthetic file with a
# modelled link, and a real MP4 played by ffmpeg/ffprobe over HTTP with real
# delays (skips without ffmpeg). Tune with IMAGETHAT_SLOW_VIDEO_MB,
# IMAGETHAT_SLOW_LATENCY_MS and IMAGETHAT_SLOW_MBPS.
slow-video-test: core/internal/gocryptfs
	cd core && go test -tags without_openssl -run SlowLink -v ./vault/

# Run the core's Go tests (skips the ones that need FUSE)
core-test:
	$(MAKE) -C core test-short
	cd gocryptfs-lib && CGO_ENABLED=1 go test -tags 'without_openssl shimtest' ./...

# Build the Go shared library the macOS app links: a cgo shim over core/vault
golib: core/internal/gocryptfs
	cd gocryptfs-lib && CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 \
		go build -tags without_openssl -buildmode=c-shared \
		-o ../build/libgocryptfs.dylib .
	rm -f build/libgocryptfs.h

# Drive the built dylib through its public C header (CLibGocryptfs/libgocryptfs.h)
# the way the app does: open, list, range reads, streaming import, replace,
# seal, move, delete, and a scan of the vault dir for leaked plaintext.
golib-test: golib
	bash gocryptfs-lib/ctest/run.sh build/libgocryptfs.dylib

# The same library for Linux (build/libgocryptfs.so). Nothing ships it; it is
# how the C API gets exercised on a Linux box or in CI without a Mac.
golib-linux: core/internal/gocryptfs
	cd gocryptfs-lib && CGO_ENABLED=1 GOOS=linux \
		go build -tags without_openssl -buildmode=c-shared \
		-o ../build/libgocryptfs.so .
	rm -f build/libgocryptfs.h

golib-linux-test: golib-linux
	bash gocryptfs-lib/ctest/run.sh build/libgocryptfs.so

# --- Go webserver ---------------------------------------------------------
# A standalone HTTP server that browses the same gocryptfs vaults from a
# browser. It is a separate Go module under webserver/ and shares no build
# state with the macOS app.

# Build the webserver binary (webserver/bin/imagethat-web)
web-build:
	$(MAKE) -C webserver build

# Build the browser UI, then the binary that embeds it
web-all:
	$(MAKE) -C webserver web build

# Run the webserver. Usage: make web-run ROOT=/path/to/vaults
web-run:
	$(MAKE) -C webserver run ROOT="$(ROOT)"

# Run the webserver's Go tests
web-test:
	$(MAKE) -C webserver test

# --- Android app ----------------------------------------------------------
# Kotlin + Compose app under android/ that embeds the Go vault engine
# (webserver/mobile) through a gomobile-built aar. Needs JDK 21, the Android
# SDK + NDK, and gomobile (see android/vaultcore/build.sh).
ANDROID_HOME ?= $(HOME)/Library/Android/sdk
JAVA_HOME ?= $(shell /usr/libexec/java_home 2>/dev/null || echo /opt/homebrew/opt/openjdk@21)
ANDROID_ENV = ANDROID_HOME=$(ANDROID_HOME) JAVA_HOME=$(JAVA_HOME)

# Build android/app/libs/vaultcore.aar from the Go engine
android-aar:
	$(ANDROID_ENV) android/vaultcore/build.sh

# Build the debug APK (android/app/build/outputs/apk/debug/app-debug.apk)
android-debug:
	cd android && $(ANDROID_ENV) ./gradlew :app:assembleDebug

# Run the Android JVM unit tests
android-test:
	cd android && $(ANDROID_ENV) ./gradlew :app:testDebugUnitTest

# Run all tests
test: test-logic test-e2e

# Copy the committed fixtures to the /tmp paths IntegrationTest reads.
# The vault was made with the real gocryptfs (password: testpass123).
test-fixtures:
	rm -rf /tmp/imagethat-test-plain /tmp/imagethat-test
	mkdir -p /tmp/imagethat-test
	cp -R Tests/fixtures/plain /tmp/imagethat-test-plain
	cp -R Tests/fixtures/vault /tmp/imagethat-test/vault

# Run logic/integration tests
test-logic: build web-build test-fixtures
	DYLD_LIBRARY_PATH=$(PWD)/build $(BIN_DIR)/IntegrationTest

# Run E2E tests (needs Screen Recording permission for the terminal)
test-e2e: app test-fixtures
	bash Tests/e2e_test.sh

# Clean all build artifacts
clean:
	rm -rf .build build
	cd gocryptfs-lib && go clean
