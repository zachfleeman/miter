CFLAGS = -O2 -Wall -Wextra -Wno-unused-parameter
FRAMEWORKS = -framework CoreFoundation -framework CoreGraphics

all: helper wmtool bordertool

helper: helper.swift
	swiftc -O helper.swift -o helper

wmtool: wmtool.swift
	swiftc -O wmtool.swift -o wmtool

bordertool: bordertool.swift
	swiftc -O bordertool.swift -o bordertool


clean:
	rm -f slsprobe helper wmtool bordertool axbench focusbench

.PHONY: all clean
