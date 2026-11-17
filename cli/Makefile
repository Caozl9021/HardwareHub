CXX := clang++
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra
LDFLAGS := -framework IOKit -framework CoreFoundation

all: build/hardwarehub

build/hardwarehub: hardwarehub.cpp
	mkdir -p build
	$(CXX) $(CXXFLAGS) hardwarehub.cpp $(LDFLAGS) -o build/hardwarehub

clean:
	rm -rf build

.PHONY: all clean
