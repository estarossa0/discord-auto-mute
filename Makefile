APP_NAME := DiscordAutoMute
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
BIN := $(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)
INSTALL_APP := $(HOME)/tools/discord-auto-mute/$(APP_NAME).app
INSTALL_BIN := $(INSTALL_APP)/Contents/MacOS/$(APP_NAME)
LOG_FILE := $(HOME)/Library/Logs/discord-auto-mute.log

.PHONY: build install auth uninstall status watch test-mute logs clean

build:
	@mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	@cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	@cp config/eval-config.ts "$(APP_BUNDLE)/Contents/Resources/eval-config.ts"
	swiftc -O -swift-version 5 \
		-framework AppKit \
		-framework CoreAudio \
		-framework Foundation \
		Sources/DiscordAutoMute/main.swift \
		-o "$(BIN)"
	codesign --force --deep --sign - --identifier local.discord.automute "$(APP_BUNDLE)"

auth:
	python3 scripts/auth.py

install: build
	bash scripts/install.sh

uninstall:
	bash scripts/uninstall.sh

status:
	"$(INSTALL_BIN)" --status

watch:
	"$(INSTALL_BIN)" --watch

test-mute:
	"$(INSTALL_BIN)" --test-mute 2

logs:
	tail -f "$(LOG_FILE)"

clean:
	rm -rf "$(BUILD_DIR)"
