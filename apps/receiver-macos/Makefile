# iDisplay Receiver: the app that turns any Mac from 2012 on into a display
# for iDisplay. The receiver itself is the vendored TargetBridge receiver in
# TBReceiverC/ (see LICENSE.targetbridge.txt).
#
# Build machine prerequisites:
#   brew install ffmpeg sdl2 pkgconf dylibbundler
#
#   make            build the receiver binary
#   make test       run the receiver's unit tests (no ffmpeg/SDL needed)
#   make app        assemble dist/iDisplay Receiver.app with its dylibs
#
# Packaging/build-catalina builds the Intel bundle with a 10.15 deployment
# target. The Homebrew build instead inherits its libraries' minimum macOS.

SHELL := /bin/bash
ROOT := $(abspath ../..)
VERSION := $(shell "$(ROOT)/scripts/version")
DIST := $(CURDIR)/dist
APP := $(DIST)/iDisplay Receiver.app
ICON := $(ROOT)/assets/iDisplay.icns
CODESIGN_IDENTITY ?= -

.PHONY: all test app clean

all:
	$(MAKE) -C TBReceiverC APP_VERSION="$(VERSION)"

test:
	$(MAKE) -C TBReceiverC test

app: all
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(APP)/Contents/Frameworks"
	install -m755 TBReceiverC/tbreceiver "$(APP)/Contents/MacOS/tbreceiver"
	install -m644 Packaging/Info.plist "$(APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $(VERSION)" "$(APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $(VERSION)" "$(APP)/Contents/Info.plist"
	install -m644 "$(ICON)" "$(APP)/Contents/Resources/iDisplay-Receiver-Icon.icns"
	install -m644 "$(ROOT)/assets/iDisplay-menu.png" "$(APP)/Contents/Resources/"
	/usr/bin/ditto Languages "$(APP)/Contents/Resources/Languages"
	install -m644 LICENSE.targetbridge.txt "$(APP)/Contents/Resources/LICENSE.targetbridge.txt"
	@if [[ -n "$(BUNDLE_NOTICES_DIR)" ]]; then /usr/bin/ditto "$(BUNDLE_NOTICES_DIR)" "$(APP)/Contents/Resources/Licenses"; fi
	@command -v dylibbundler >/dev/null || { echo "dylibbundler is required: brew install dylibbundler" >&2; exit 2; }
	dylibbundler -of -cd -b $(if $(BUNDLE_LIBRARY_PATH),-s "$(BUNDLE_LIBRARY_PATH)") \
		-x "$(APP)/Contents/MacOS/tbreceiver" \
		-d "$(APP)/Contents/Frameworks" \
		-p @executable_path/../Frameworks/
	/bin/bash Packaging/verify-bundle "$(APP)"
	/usr/bin/codesign --force --deep --sign "$(CODESIGN_IDENTITY)" "$(APP)"
	/usr/bin/codesign --verify --deep --strict "$(APP)"
	@echo "built $(APP)"

clean:
	$(MAKE) -C TBReceiverC clean
	rm -rf "$(DIST)"
