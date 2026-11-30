BINARY := .build/release/fan_control
INSTALL_DIR := /usr/local/bin

build:
	swift build -c release

install: build
	sudo install -o root -g wheel -m 0755 -d $(INSTALL_DIR)
	sudo install -o root -g wheel -m 0755 $(BINARY) $(INSTALL_DIR)/fan_control

clean:
	swift package clean

.PHONY: build install clean
