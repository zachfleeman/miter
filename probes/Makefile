CFLAGS = -O2 -Wall -Wextra -Wno-unused-parameter
FRAMEWORKS = -framework CoreFoundation -framework CoreGraphics

all: helper helperapp wmtool bordertool

helper: helper.swift
	swiftc -O helper.swift -o helper

# The helper as an app bundle, so it has a bundle id (for what Miter keeps per app).
helperapp: helper.swift helperapp.plist
	mkdir -p HelperApp.app/Contents/MacOS
	cp helperapp.plist HelperApp.app/Contents/Info.plist
	swiftc -O helper.swift -o HelperApp.app/Contents/MacOS/helperapp

wmtool: wmtool.swift
	swiftc -O wmtool.swift -o wmtool

bordertool: bordertool.swift
	swiftc -O bordertool.swift -o bordertool


clean:
	rm -f slsprobe helper wmtool bordertool axbench focusbench
	rm -rf HelperApp.app

.PHONY: all clean helperapp
