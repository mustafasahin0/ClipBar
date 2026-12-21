VERSION := 1.0.1
APP := ClipBar.app
BIN := $(APP)/Contents/MacOS/ClipBar
PLIST := $(APP)/Contents/Info.plist
ICNS := Resources/AppIcon.icns
BUNDLE_ICNS := $(APP)/Contents/Resources/AppIcon.icns
DMG := dist/ClipBar-$(VERSION)-universal.dmg

C_SRCS := src/CBEngine.c
OBJC_SRCS := src/CBHotKey.m src/CBClipboardMonitor.m src/CBStatusDisplay.m src/CBPopover.m src/CBPreviewPanel.m src/CBAppDelegate.m src/main.m
HEADERS := src/CBEngine.h src/CBHotKey.h src/CBClipboardMonitor.h src/CBStatusDisplay.h src/CBPopover.h src/CBPreviewPanel.h src/CBAppDelegate.h

CFLAGS := -Oz -flto -fvisibility=hidden -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=13.0
OBJC_FLAGS := -fobjc-arc
TEST_CFLAGS := -Os -Wall -Wextra -Werror -Wno-unused-parameter -mmacosx-version-min=13.0
LDFLAGS := -Wl,-dead_strip \
           -framework AppKit \
           -framework ApplicationServices \
           -framework Carbon \
           -framework CoreText \
           -framework QuartzCore \
           -framework ServiceManagement

.PHONY: all universal test icon preview dmg install run clean

all: $(BIN) $(PLIST) $(BUNDLE_ICNS)
	codesign --force --deep --sign - $(APP)

$(BIN): $(C_SRCS) $(OBJC_SRCS) $(HEADERS)
	@mkdir -p $(APP)/Contents/MacOS /tmp/cb-build
	clang $(CFLAGS) -c src/CBEngine.c -o /tmp/cb-build/CBEngine.o
	clang $(CFLAGS) $(OBJC_FLAGS) $(LDFLAGS) /tmp/cb-build/CBEngine.o $(OBJC_SRCS) -o $(BIN)
	strip -x $(BIN)
	rm -rf /tmp/cb-build

universal: $(PLIST) $(BUNDLE_ICNS)
	@mkdir -p $(APP)/Contents/MacOS /tmp/cb-build
	clang $(CFLAGS) -arch arm64 -c src/CBEngine.c -o /tmp/cb-build/CBEngine-arm64.o
	clang $(CFLAGS) -arch arm64 $(OBJC_FLAGS) $(LDFLAGS) /tmp/cb-build/CBEngine-arm64.o $(OBJC_SRCS) -o /tmp/cb-build/ClipBar-arm64
	clang $(CFLAGS) -arch x86_64 -c src/CBEngine.c -o /tmp/cb-build/CBEngine-x86_64.o
	clang $(CFLAGS) -arch x86_64 $(OBJC_FLAGS) $(LDFLAGS) /tmp/cb-build/CBEngine-x86_64.o $(OBJC_SRCS) -o /tmp/cb-build/ClipBar-x86_64
	lipo -create /tmp/cb-build/ClipBar-arm64 /tmp/cb-build/ClipBar-x86_64 -output $(BIN)
	strip -x $(BIN)
	rm -rf /tmp/cb-build
	codesign --force --deep --sign - $(APP)

test: src/CBEngine.c src/CBEngine.h tests/test_clipbar.m
	@mkdir -p /tmp/cb-build
	clang $(TEST_CFLAGS) -c src/CBEngine.c -o /tmp/cb-build/CBEngine-test.o
	clang $(TEST_CFLAGS) $(OBJC_FLAGS) /tmp/cb-build/CBEngine-test.o tests/test_clipbar.m -o /tmp/cb-build/test_clipbar
	/tmp/cb-build/test_clipbar
	rm -rf /tmp/cb-build

$(ICNS): scripts/make_icon.m
	@mkdir -p Resources docs /tmp/ClipBar.iconset
	clang -Os -fobjc-arc -framework AppKit -framework CoreGraphics scripts/make_icon.m -o /tmp/cb_make_icon
	/tmp/cb_make_icon /tmp/ClipBar.iconset docs/icon.png
	iconutil -c icns /tmp/ClipBar.iconset -o $(ICNS)
	rm -rf /tmp/ClipBar.iconset /tmp/cb_make_icon

icon: $(ICNS)

preview: scripts/make_preview.m src/CBEngine.c src/CBPopover.m src/CBPreviewPanel.m
	@mkdir -p docs /tmp/cb-build
	clang -Os -c src/CBEngine.c -o /tmp/cb-build/CBEngine-prev.o
	clang -Os -fobjc-arc -framework AppKit -framework CoreGraphics -framework CoreText -framework QuartzCore /tmp/cb-build/CBEngine-prev.o src/CBPopover.m src/CBPreviewPanel.m scripts/make_preview.m -o /tmp/cb-build/cb_make_preview
	/tmp/cb-build/cb_make_preview docs/preview.png
	rm -rf /tmp/cb-build

$(BUNDLE_ICNS): $(ICNS)
	@mkdir -p $(APP)/Contents/Resources
	cp $(ICNS) $(BUNDLE_ICNS)

$(PLIST): Info.plist
	@mkdir -p $(APP)/Contents
	cp Info.plist $(PLIST)

dmg: universal
	@mkdir -p dist
	rm -rf /tmp/cb-dmg-stage $(DMG)
	mkdir -p /tmp/cb-dmg-stage
	cp -R $(APP) /tmp/cb-dmg-stage/
	ln -s /Applications /tmp/cb-dmg-stage/Applications
	hdiutil create -volname "ClipBar" -srcfolder /tmp/cb-dmg-stage -ov -format UDZO $(DMG)
	rm -rf /tmp/cb-dmg-stage
	@ls -lh $(DMG)

install: universal
	rm -rf /Applications/$(APP)
	cp -R $(APP) /Applications/$(APP)

run: all
	open $(APP)

clean:
	rm -rf $(APP) dist /tmp/cb-build
