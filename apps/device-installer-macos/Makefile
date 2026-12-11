SHELL := /bin/bash

CONFIGURATION ?= release
ROOT := $(abspath ../..)
override VERSION := $(shell "$(ROOT)/scripts/version")
# One iDisplay.app per kind of Mac, the same app on both Macs of a session:
# each holds the controller, the sending helper and the receiver. ARCH picks
# which one to build and defaults to this Mac's own.
#
#   make ARCH=arm64     dist/iDisplay.app        dist/iDisplay.pkg
#   make ARCH=x86_64    dist/intel/iDisplay.app  dist/intel/iDisplay-Intel.pkg
ARCH ?= $(shell uname -m)
ifeq ($(ARCH),arm64)
DIST := $(CURDIR)/dist
PACKAGE := $(DIST)/iDisplay.pkg
else ifeq ($(ARCH),x86_64)
DIST := $(CURDIR)/dist/intel
PACKAGE := $(DIST)/iDisplay-Intel.pkg
else
$(error ARCH must be arm64 or x86_64, not "$(ARCH)")
endif
PKG_ROOT := $(DIST)/pkgroot
HOST_APP := $(DIST)/iDisplay.app
CONTROLLER_APP := $(PKG_ROOT)/Applications/iDisplay.app
UNINSTALLER_APP := $(PKG_ROOT)/Applications/Utilities/iDisplay/Remove iDisplay.app
# STAGE holds the stripped binaries between the build and the bundle.
STAGE := $(DIST)/stage
CONTROLLER_BINARY := $(STAGE)/idisplay-controller
UNINSTALLER_BINARY := $(STAGE)/idisplay-uninstaller
HELPER_BINARY := $(STAGE)/idisplay-helper
RECEIVER_BINARY := $(STAGE)/idisplay-receiver
RECEIVER_DIR := $(ROOT)/apps/receiver-macos
ENTITLEMENTS := $(CURDIR)/Packaging/iDisplay.entitlements
# The whole app, every file counted; `make verify-app` fails above it. An app
# is about 2.6 MB. Binaries that lost their strip step, or a library copied
# into the bundle, go past 4 MB.
APP_SIZE_LIMIT := 4000000
AUDIO_DRIVER := $(ROOT)/apps/audio-driver-macos/build/iDisplayAudio.driver
APP_ICON := $(ROOT)/assets/iDisplay.icns
SCRIPTS := $(CURDIR)/Packaging/scripts
PACKAGE_ID := com.iDisplay.pkg
GIT_HEAD := $(shell git -C "$(ROOT)" rev-parse HEAD 2>/dev/null || printf 'unknown')

CODESIGN_IDENTITY ?= -
INSTALLER_IDENTITY ?=

ifeq ($(CODESIGN_IDENTITY),-)
CODESIGN_FLAGS :=
else
CODESIGN_FLAGS := --options runtime --timestamp
endif

.PHONY: all pkg build build-app app assemble clean verify verify-app

all: pkg

# $(call product,<package directory>,<product>) builds one Swift product for
# ARCH into STAGE and strips it. SwiftPM leaves every symbol in a release
# binary; stripped, the controller and the helper are less than half their
# size.
#
# The binary is copied out at once: some SwiftPM versions write every
# architecture to the same directory, where a later build for the other
# architecture replaces this one.
define product
	mkdir -p "$(STAGE)"
	swift build -c "$(CONFIGURATION)" --arch $(ARCH) --package-path "$(1)"
	cp "$$(swift build -c "$(CONFIGURATION)" --arch $(ARCH) --package-path "$(1)" --show-bin-path)/$(2)" "$(STAGE)/$(2)"
	/usr/bin/strip -rSTx "$(STAGE)/$(2)" 2>/dev/null
endef

build-app:
	$(call product,$(ROOT)/apps/helper-macos,idisplay-helper)
	$(call product,$(ROOT)/apps/controller-macos,idisplay-controller)
	/bin/bash "$(RECEIVER_DIR)/Packaging/build-embedded" "$(STAGE)" $(ARCH)

build: build-app
	$(MAKE) -C "$(ROOT)/apps/audio-driver-macos" driver \
		ARCHS="$(ARCH)" \
		CODESIGN_IDENTITY="$(CODESIGN_IDENTITY)" \
		CODESIGN_FLAGS="$(CODESIGN_FLAGS)"
	$(call product,$(CURDIR),idisplay-uninstaller)

app: build-app
	rm -rf "$(HOST_APP)"
	mkdir -p "$(HOST_APP)/Contents/MacOS" "$(HOST_APP)/Contents/Helpers" "$(HOST_APP)/Contents/Resources"
	install -m755 "$(CONTROLLER_BINARY)" "$(HOST_APP)/Contents/MacOS/idisplay-controller"
	install -m755 "$(RECEIVER_BINARY)" "$(HOST_APP)/Contents/MacOS/idisplay-receiver"
	install -m755 "$(HELPER_BINARY)" "$(HOST_APP)/Contents/Helpers/idisplay-helper"
	install -m644 "$(ROOT)/apps/controller-macos/Packaging/Info.plist" "$(HOST_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $(VERSION)" "$(HOST_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $(VERSION)" "$(HOST_APP)/Contents/Info.plist"
	install -m644 "$(APP_ICON)" "$(ROOT)/assets/iDisplay-menu.png" "$(HOST_APP)/Contents/Resources/"
	printf '%s\n' "$(GIT_HEAD)" > "$(HOST_APP)/Contents/Resources/git-head.txt"
	/usr/bin/ditto "$(RECEIVER_DIR)/Languages" "$(HOST_APP)/Contents/Resources/Languages"
	/usr/bin/ditto "$(STAGE)/Licenses" "$(HOST_APP)/Contents/Resources/Licenses"
	mkdir -p "$(HOST_APP)/Contents/Resources/Fonts"
	install -m644 "$(ROOT)/assets/fonts/Newsreader.ttf" "$(ROOT)/assets/fonts/DMSans.ttf" "$(HOST_APP)/Contents/Resources/Fonts/"
	install -m644 "$(ROOT)/assets/fonts/LICENSE.Newsreader.txt" "$(ROOT)/assets/fonts/LICENSE.DMSans.txt" "$(HOST_APP)/Contents/Resources/Licenses/"
	/usr/bin/codesign --force $(CODESIGN_FLAGS) --sign "$(CODESIGN_IDENTITY)" "$(HOST_APP)/Contents/Helpers/idisplay-helper"
	/usr/bin/codesign --force $(CODESIGN_FLAGS) --entitlements "$(ENTITLEMENTS)" --sign "$(CODESIGN_IDENTITY)" "$(HOST_APP)/Contents/MacOS/idisplay-receiver"
	/usr/bin/codesign --force $(CODESIGN_FLAGS) --entitlements "$(ENTITLEMENTS)" --sign "$(CODESIGN_IDENTITY)" "$(HOST_APP)"
	/usr/bin/codesign --verify --deep --strict "$(HOST_APP)"

verify-app: app
	/usr/bin/plutil -lint "$(HOST_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$(HOST_APP)/Contents/Info.plist" | grep -Fx true
	/usr/libexec/PlistBuddy -c 'Print :NSCameraUsageDescription' "$(HOST_APP)/Contents/Info.plist" >/dev/null
	/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$(HOST_APP)/Contents/Info.plist" >/dev/null
	@set -e; for binary in MacOS/idisplay-controller MacOS/idisplay-receiver Helpers/idisplay-helper; do \
		test "$$(/usr/bin/lipo -archs "$(HOST_APP)/Contents/$$binary")" = "$(ARCH)" || \
			{ echo "$$binary is not a $(ARCH) binary" >&2; exit 1; }; \
	done
	@test -s "$(HOST_APP)/Contents/Resources/Languages/en.json"
	@test -s "$(HOST_APP)/Contents/Resources/Fonts/Newsreader.ttf"
	@test -s "$(HOST_APP)/Contents/Resources/Fonts/DMSans.ttf"
	@if /usr/bin/arch -$(ARCH) /usr/bin/true 2>/dev/null; then \
		set -ex; \
		"$(HOST_APP)/Contents/Helpers/idisplay-helper" --self-test; \
		"$(HOST_APP)/Contents/MacOS/idisplay-receiver" --permission-status; \
	else \
		echo "This Mac cannot run $(ARCH) code: the helper and receiver self-checks did not run."; \
	fi
	@size="$$(find "$(HOST_APP)" -type f -exec stat -f %z {} + | awk '{ total += $$1 } END { print total }')"; \
	echo "iDisplay.app is $$size bytes ($(ARCH))"; \
	test "$$size" -le $(APP_SIZE_LIMIT) || \
		{ echo "iDisplay.app is past its $(APP_SIZE_LIMIT) byte budget" >&2; exit 1; }

assemble: app build
	rm -rf "$(PKG_ROOT)"
	mkdir -p "$(PKG_ROOT)/Applications" \
		"$(UNINSTALLER_APP)/Contents/MacOS" \
		"$(UNINSTALLER_APP)/Contents/Resources" \
		"$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL"
	/usr/bin/ditto "$(HOST_APP)" "$(CONTROLLER_APP)"

	install -m755 "$(UNINSTALLER_BINARY)" "$(UNINSTALLER_APP)/Contents/MacOS/idisplay-uninstaller"
	install -m644 Packaging/Info-uninstaller.plist "$(UNINSTALLER_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $(VERSION)" "$(UNINSTALLER_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $(VERSION)" "$(UNINSTALLER_APP)/Contents/Info.plist"
	install -m644 "$(APP_ICON)" "$(UNINSTALLER_APP)/Contents/Resources/iDisplay.icns"
	/usr/bin/codesign --force $(CODESIGN_FLAGS) --sign "$(CODESIGN_IDENTITY)" "$(UNINSTALLER_APP)"
	/usr/bin/codesign --verify --strict "$(UNINSTALLER_APP)"

	/usr/bin/ditto "$(AUDIO_DRIVER)" "$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver"
	/usr/bin/codesign --verify --strict "$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver"

pkg: assemble
	@if [[ -n "$(INSTALLER_IDENTITY)" && "$(CODESIGN_IDENTITY)" == "-" ]]; then \
		echo "INSTALLER_IDENTITY requires a Developer ID Application CODESIGN_IDENTITY." >&2; \
		exit 2; \
	fi
	@if [[ -n "$(INSTALLER_IDENTITY)" ]]; then \
		/usr/bin/pkgbuild \
			--root "$(PKG_ROOT)" \
			--scripts "$(SCRIPTS)" \
			--identifier "$(PACKAGE_ID)" \
			--version "$(VERSION)" \
			--install-location / \
			--ownership recommended \
			--sign "$(INSTALLER_IDENTITY)" \
			"$(PACKAGE)"; \
	else \
		/usr/bin/pkgbuild \
			--root "$(PKG_ROOT)" \
			--scripts "$(SCRIPTS)" \
			--identifier "$(PACKAGE_ID)" \
			--version "$(VERSION)" \
			--install-location / \
			--ownership recommended \
			"$(PACKAGE)"; \
	fi
	@echo "Built $(PACKAGE)"
	@if [[ "$(CODESIGN_IDENTITY)" == "-" ]]; then \
		echo "App components were ad-hoc signed for local development."; \
	else \
		echo "App components were signed with $(CODESIGN_IDENTITY)."; \
	fi

verify: pkg
	/usr/bin/plutil -lint "$(CONTROLLER_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$(CONTROLLER_APP)/Contents/Info.plist" | grep -Fx 'com.mattiaippoliti.idisplay.controller'
	/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$(CONTROLLER_APP)/Contents/Info.plist" | grep -Fx 'iDisplay.icns'
	/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(CONTROLLER_APP)/Contents/Info.plist" | grep -Fx "$(VERSION)"
	/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$(CONTROLLER_APP)/Contents/Info.plist" | grep -Fx "$(VERSION)"
	@test -x "$(CONTROLLER_APP)/Contents/Helpers/idisplay-helper"
	@test -x "$(CONTROLLER_APP)/Contents/MacOS/idisplay-receiver"
	@test -s "$(CONTROLLER_APP)/Contents/Resources/git-head.txt"
	/usr/bin/codesign --verify --deep --strict "$(CONTROLLER_APP)"

	/usr/bin/plutil -lint "$(UNINSTALLER_APP)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$(UNINSTALLER_APP)/Contents/Info.plist" | grep -Fx 'com.mattiaippoliti.idisplay.uninstaller'
	/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$(UNINSTALLER_APP)/Contents/Info.plist" | grep -Fx 'iDisplay.icns'
	/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(UNINSTALLER_APP)/Contents/Info.plist" | grep -Fx "$(VERSION)"
	/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$(UNINSTALLER_APP)/Contents/Info.plist" | grep -Fx "$(VERSION)"
	/usr/bin/codesign --verify --strict "$(UNINSTALLER_APP)"

	@test -d "$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver"
	/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver/Contents/Info.plist" | grep -Fx "$(VERSION)"
	/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver/Contents/Info.plist" | grep -Fx "$(VERSION)"
	/usr/bin/codesign --verify --strict "$(PKG_ROOT)/Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver"
	/bin/sh -n "$(SCRIPTS)/preinstall"
	/bin/sh -n "$(SCRIPTS)/postinstall"
	/usr/sbin/pkgutil --payload-files "$(PACKAGE)" | grep -F 'Applications/iDisplay.app/Contents/MacOS/idisplay-controller'
	/usr/sbin/pkgutil --payload-files "$(PACKAGE)" | grep -F 'Applications/iDisplay.app/Contents/Helpers/idisplay-helper'
	/usr/sbin/pkgutil --payload-files "$(PACKAGE)" | grep -F 'Applications/iDisplay.app/Contents/MacOS/idisplay-receiver'
	/usr/sbin/pkgutil --payload-files "$(PACKAGE)" | grep -F 'Applications/Utilities/iDisplay/Remove iDisplay.app'
	/usr/sbin/pkgutil --payload-files "$(PACKAGE)" | grep -F 'Library/Audio/Plug-Ins/HAL/iDisplayAudio.driver'
	@if [[ -n "$(INSTALLER_IDENTITY)" ]]; then \
		/usr/sbin/pkgutil --check-signature "$(PACKAGE)"; \
	fi

# Only this ARCH's outputs: the Intel app lives in a folder inside the Apple
# silicon one, and cleaning one must not take the other with it.
clean:
	rm -rf "$(STAGE)" "$(PKG_ROOT)" "$(HOST_APP)" "$(PACKAGE)"
