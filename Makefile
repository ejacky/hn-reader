# Derived from git: exact vX.Y.Z tag -> X.Y.Z; otherwise <last tag>+<sha7> (SemVer build metadata)
VERSION ?= $(shell git describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null | sed 's/^v//')
ifeq ($(strip $(VERSION)),)
VERSION := $(shell base=$$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//'); if [ -n "$$base" ]; then echo "$$base+$$(git rev-parse --short=7 HEAD)"; else echo "0.0.0+$$(git rev-parse --short=7 HEAD)"; fi)
endif
COMMIT ?= $(shell git rev-parse HEAD 2>/dev/null)

.PHONY: build run dev extension i18n-check store-copy clean install-service uninstall-service start-service release

build:
	cd server && go build -ldflags "-X main.Version=$(VERSION) -X main.Commit=$(COMMIT)" -o hn-reader.exe ./cmd/hn-reader

run: build
	cd server && .\hn-reader.exe

dev:
	cd server && go run -ldflags "-X main.Version=$(VERSION) -X main.Commit=$(COMMIT)" ./cmd/hn-reader

extension:
	@echo "Load extension from ./extension in Chrome developer mode"

i18n-check:
	node scripts/check-i18n.mjs

# 生成可直接粘贴到 Chrome Web Store 后台的纯文本（版本说明取自该目录的 whats-new.md）
store-copy:
	node scripts/store-copy.mjs docs/releases/v$(VERSION)

clean:
	cd server && del hn-reader.exe hn-reader.db
	cd installer && del HNReader-Setup-*.exe legacy-cleanup.exe

install-service: build
	@echo "Requires Administrator privileges"
	cd server && .\hn-reader.exe -install

uninstall-service: build
	@echo "Requires Administrator privileges"
	cd server && .\hn-reader.exe -uninstall

start-service: build
	cd server && .\hn-reader.exe -run-service

release:
	cd server && go build -ldflags "-s -w -H windowsgui -X main.Version=$(VERSION) -X main.Commit=$(COMMIT)" -o hn-reader.exe ./cmd/hn-reader
	cd installer && makensis -INPUTCHARSET UTF8 legacy-cleanup.nsi
	cd installer && makensis -INPUTCHARSET UTF8 -DPRODUCT_VERSION=$(VERSION) setup.nsi
	@echo "Installer: installer/HNReader-Setup-$(VERSION).exe"
	@echo "Legacy helper: installer/legacy-cleanup.exe"
