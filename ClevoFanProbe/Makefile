SDK := /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk
KHEADERS := $(SDK)/System/Library/Frameworks/Kernel.framework/Headers

CXX := clang++
CXXFLAGS := -arch x86_64 -std=c++17 -O2 -Wall -Wextra \
	-fapple-kext -mkernel -nostdlib \
	-fno-builtin -fno-exceptions -fno-rtti -fno-common \
	-DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT \
	-isysroot $(SDK) -I$(KHEADERS)

LDFLAGS := -arch x86_64 -mkernel -nostdlib -Xlinker -kext

KEXT := build/ClevoFanProbe.kext
CONTENTS := $(KEXT)/Contents
MACOS := $(CONTENTS)/MacOS

all: $(KEXT)

$(KEXT): ClevoFanProbe.cpp Info.plist
	mkdir -p $(MACOS)
	$(CXX) $(CXXFLAGS) -c ClevoFanProbe.cpp -o build/ClevoFanProbe.o
	$(CXX) $(LDFLAGS) build/ClevoFanProbe.o -lkmod -o $(MACOS)/ClevoFanProbe
	cp Info.plist $(CONTENTS)/Info.plist
	plutil -lint $(CONTENTS)/Info.plist
	otool -hv $(MACOS)/ClevoFanProbe

clean:
	rm -rf build

.PHONY: all clean
