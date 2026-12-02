CFLAGS = -O2 -Wall -Wextra -Wno-unused-parameter
FRAMEWORKS = -framework CoreFoundation -framework CoreGraphics

all: slsprobe libslstests.dylib helper wmtool

slsprobe: slsprobe.c slstests.c
	clang $(CFLAGS) $(FRAMEWORKS) -o $@ slsprobe.c

libslstests.dylib: slstests.c
	clang $(CFLAGS) $(FRAMEWORKS) -dynamiclib -o $@ slstests.c

helper: helper.swift
	swiftc -O helper.swift -o helper

wmtool: wmtool.swift
	swiftc -O wmtool.swift -o wmtool

clean:
	rm -f slsprobe libslstests.dylib helper wmtool

.PHONY: all clean
