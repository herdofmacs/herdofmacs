SWIFT ?= swift
SWIFT_FLAGS ?=
JOBS ?= 4
ARGS ?=
# What `herd version` prints: v1.2.3 gives 1.2.3, and 2 commits later 1.2.3-2-gabc1234.
HERD_VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null | sed 's/^v//')
export HERD_VERSION

.DEFAULT_GOAL := help
.PHONY: help deps build app linux test lint smoke ci ci-local clean run install install-bin install-dry-run uninstall healthcheck tempwatch bot update temps commands credentials-check reboot

help: ## Show this help
	@echo "Usage: make <target> [ARGS=\"...\"]"
	@awk -F ':.*## ' '/^[a-z -]+:.*## /{printf "  %-46s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# Homebrew dependencies (Brewfile). Homebrew only loads non-official tap
# casks once they are trusted.
#
# Then Xcode, for XCTest (`make test`): installed with xcodes if there is
# none (asks for an Apple ID, 2FA and sudo), otherwise selected if the
# active developer directory is still the Command Line Tools, and its
# license accepted. Interactive the first time; a no-op afterwards.
deps: ## Install Homebrew dependencies and Xcode
	brew trust --cask dotsecenv/tap/dotsecenv
	brew bundle --file Brewfile
	@xcode=$$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1); \
	if [ -z "$$xcode" ]; then \
	  echo "Installing the latest Xcode with xcodes"; \
	  xcodes install --latest --select --experimental-unxip --empty-trash || exit; \
	elif ! xcode-select -p | grep -q '\.app/'; then \
	  echo "Selecting $$xcode (sudo)"; \
	  sudo xcode-select --switch "$$xcode" || exit; \
	fi; \
	if ! xcodebuild -license check >/dev/null 2>&1; then \
	  echo "Accepting the Xcode license (sudo)"; \
	  sudo xcodebuild -license accept; \
	fi

build: ## Build bin/herd
	$(SWIFT) build -c release --jobs $(JOBS) $(SWIFT_FLAGS)
	@mkdir -p bin
	@cp "$$($(SWIFT) build -c release --show-bin-path $(SWIFT_FLAGS))/herd" bin/herd.new
	@chmod 755 bin/herd.new
	@mv -f bin/herd.new bin/herd
	@ln -sf herd bin/apple-temps

app: ## Build an unsigned dist/HerdOfMacs.app (VERSION=x.y.z)
	JOBS=$(JOBS) scripts/build-app.sh "$(VERSION)"

linux: ## On Linux: build dist/herd-linux-<arch>.tar.gz (VERSION=x.y.z)
	JOBS=$(JOBS) scripts/build-linux.sh "$(VERSION)"

test: ## Run the tests
	$(SWIFT) test --jobs $(JOBS) $(SWIFT_FLAGS)

lint: ## Check the shell scripts
	@for file in install.sh scripts/*.sh; do bash -n "$$file" || exit; done
	shellcheck -x install.sh scripts/*.sh

smoke: build ## Check the built CLI offline
	bin/herd --help
	@bin/herd version | grep -qx "herd $(HERD_VERSION)"
	@bin/apple-temps --help 2>&1 | grep -qE '^Usage: herd |This command requires macOS'
	bin/herd run bot --print-commands
	bin/herd install --dry-run
	@! bin/herd invalid-command >/dev/null 2>&1

ci: lint test smoke ## Run lint, test and smoke

ci-local: ## Run the macOS CI job here and label the pull request, so GitHub skips it
	scripts/ci-local.sh

run: build ## Run bin/herd with ARGS
	bin/herd $(ARGS)

install: build ## Install links, configuration and jobs
	bin/herd install $(ARGS)

install-bin: build ## Install only the CLI, without jobs or Telegram
	mkdir -p "$$HOME/.local/bin"
	install -m 755 bin/herd "$$HOME/.local/bin/herd.new"
	mv -f "$$HOME/.local/bin/herd.new" "$$HOME/.local/bin/herd"

install-dry-run: build ## Show what install would do
	bin/herd install --dry-run

uninstall: build ## Remove links and jobs (ARGS=--dry-run)
	bin/herd uninstall $(ARGS)

healthcheck tempwatch bot update: build ## Run one herd job
	bin/herd run $@ $(ARGS)

temps: build ## Print every temperature as JSON
	bin/herd read temps

commands: build ## List the Telegram commands
	bin/herd run bot --print-commands

credentials-check: build ## Check access to the Telegram secrets
	bin/herd check credentials

clean: ## Remove build output
	$(SWIFT) package clean
	rm -f bin/herd bin/herd.new bin/apple-temps
	rm -rf dist

# Local planned restart that skips the FileVault unlock screen once.
# Interactive: sudo and fdesetup each ask for your password; nothing is
# stored. Run it from a terminal (SSH works), not from a launchd job.
reboot: ## Restart this Mac once without the FileVault unlock
	@[ "$$(fdesetup isactive 2>/dev/null)" = true ] || { echo "FileVault is off; a plain restart needs no unlock: sudo shutdown -r now"; exit 1; }
	@[ "$$(fdesetup supportsauthrestart 2>/dev/null)" = true ] || { echo "This Mac doesn't support authenticated restarts"; exit 1; }
	sudo fdesetup authrestart
