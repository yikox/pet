# The standard build needs only the macOS Command Line Tools.
ROOT := build$(if $(strip $(CUBISM_SDK)),/Live2D)
APP := $(ROOT)/Pet.app
BIN := $(APP)/Contents/MacOS
RES := $(APP)/Contents/Resources
CACHE := $(shell getconf DARWIN_USER_TEMP_DIR)pet-swift-build
SWIFTC := xcrun swiftc -swift-version 5 -O -target $(shell uname -m)-apple-macosx14.0 -module-cache-path $(CACHE)/modules
ESBUILD ?= esbuild

.PHONY: all bundle live2d
all: bundle
	codesign --force --sign - $(APP)
	codesign --verify --strict $(APP)
	@echo "Built $(APP)"

ARTWORK := WhaleGirl.png WhaleGirlBlink.png WhaleGirl-LICENSE.txt
bundle: $(BIN)/Pet $(BIN)/petctl $(RES)/Pet.icns $(addprefix $(RES)/,$(ARTWORK)) $(APP)/Contents/Info.plist

$(BIN)/Pet: $(wildcard Sources/App/*.swift Sources/Avatar/*.swift Sources/Messages/*.swift Sources/Transport/*.swift) Makefile
	@mkdir -p $(BIN) $(CACHE)
	$(SWIFTC) $(filter %.swift,$^) -o $@

$(BIN)/petctl: $(wildcard Sources/CLI/*.swift Sources/Transport/*.swift) Makefile
	@mkdir -p $(BIN) $(CACHE)
	$(SWIFTC) $(filter %.swift,$^) -o $@
	codesign --force --sign - --identifier local.pet.desktop.petctl $@

$(APP)/Contents/Info.plist: Resources/Info.plist
	@mkdir -p $(@D)
	plutil -lint $<
	cp $< $@

$(RES)/%: Artwork/%
	@mkdir -p $(RES)
	install -m 644 $< $@

$(RES)/Pet.icns: Artwork/WhaleGirl.png Tools/Icon.swift
	@mkdir -p $(RES) $(CACHE)/Pet.iconset
	xcrun swift -module-cache-path $(CACHE)/modules Tools/Icon.swift $< $(CACHE)/Pet.iconset
	iconutil -c icns $(CACHE)/Pet.iconset -o $@

ifneq ($(strip $(CUBISM_SDK)),)
bundle: live2d
live2d:
	@test -f "$(CUBISM_SDK)/Core/live2dcubismcore.min.js" && test -d "$(CUBISM_SDK)/Framework/Shaders/WebGL" || \
		{ echo 'CUBISM_SDK must point to the unpacked Cubism SDK for Web 5-r.5.' >&2; exit 1; }
	@mkdir -p $(RES)/Live2D/shaders
	"$(ESBUILD)" Sources/Live2D/idle.ts --bundle --target=safari17 --alias:@framework="$$(realpath "$(CUBISM_SDK)/Framework/src")" --outfile=$(RES)/Live2D/idle.js
	cp Sources/Live2D/index.html "$(CUBISM_SDK)/Core/live2dcubismcore.min.js" $(RES)/Live2D/
	cp -R "$(CUBISM_SDK)/Framework/Shaders/WebGL/." $(RES)/Live2D/shaders/
endif
