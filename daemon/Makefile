CXX := clang++
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra
LDFLAGS := -framework IOKit -framework CoreFoundation

all: build/hardwarehubd

build/hardwarehubd: hardwarehubd.cpp
	mkdir -p build
	$(CXX) $(CXXFLAGS) hardwarehubd.cpp $(LDFLAGS) -o build/hardwarehubd

clean:
	rm -rf build

.PHONY: all clean
