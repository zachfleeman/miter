CFLAGS = -O2 -Wall -Wextra -Wno-unused-parameter
FRAMEWORKS = -framework CoreFoundation -framework CoreGraphics

all: slsprobe helper wmtool

slsprobe: slsprobe.c slstests.c
	clang $(CFLAGS) $(FRAMEWORKS) -o $@ slsprobe.c

helper: helper.swift
	swiftc -O helper.swift -o helper

wmtool: wmtool.swift
	swiftc -O wmtool.swift -o wmtool

clean:
	rm -f slsprobe helper wmtool axbench focusbench

.PHONY: all clean
