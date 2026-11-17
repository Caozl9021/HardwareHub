CXX := clang++
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra -fobjc-arc
LDFLAGS := -framework Cocoa -framework IOKit -framework CoreFoundation

APP := build/Hardware\ Hub.app
MACOS := $(APP)/Contents/MacOS
RES := $(APP)/Contents/Resources

all: $(APP)

$(APP): HardwareHubApp.mm Info.plist AppIcon.icns
	mkdir -p $(MACOS) $(RES)
	$(CXX) $(CXXFLAGS) HardwareHubApp.mm $(LDFLAGS) -o $(MACOS)/HardwareHub
	cp Info.plist $(APP)/Contents/Info.plist
	cp AppIcon.icns $(RES)/AppIcon.icns
	plutil -lint $(APP)/Contents/Info.plist

clean:
	rm -rf build

.PHONY: all clean
