CFLAGS = -O2 -Wall -Wextra -Wno-unused-parameter
FRAMEWORKS = -framework CoreFoundation -framework CoreGraphics

all: slsprobe libslstests.dylib helper

slsprobe: slsprobe.c slstests.c
	clang $(CFLAGS) $(FRAMEWORKS) -o $@ slsprobe.c

libslstests.dylib: slstests.c
	clang $(CFLAGS) $(FRAMEWORKS) -dynamiclib -o $@ slstests.c

helper: helper.swift
	swiftc -O helper.swift -o helper

clean:
	rm -f slsprobe libslstests.dylib helper

.PHONY: all clean
