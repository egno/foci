APP := build/Foci.app
INSTALL_DIR := $(HOME)/Applications

.PHONY: build test app install release cask run log clean e2e

build:
	swift build

test:
	swift test

# The saved version, or the git tag's when it differs, e.g. 1.0.4-dirty for a build with local changes.
app:
	scripts/bundle.sh

# Quits the running Foci (it restores parked windows on quit), installs and starts the new one.
install: app
	-pkill -TERM -x foci; while pgrep -x foci >/dev/null; do sleep 0.2; done
	mkdir -p $(INSTALL_DIR)
	rm -rf $(INSTALL_DIR)/Foci.app
	cp -R $(APP) $(INSTALL_DIR)/Foci.app
	mkdir -p $(HOME)/.local/bin
	ln -sf $(INSTALL_DIR)/Foci.app/Contents/MacOS/foci $(HOME)/.local/bin/foci
	open $(INSTALL_DIR)/Foci.app

# build/Foci-<version>.dmg and .zip for a GitHub release: universal, signed ad hoc, see scripts/release.sh.
release:
	scripts/release.sh

# Casks/foci.rb in the Homebrew tap for this version's DMG: make cask TAP=~/proj/homebrew-tap
cask:
	scripts/cask.sh

run: build
	swift run foci

log:
	log stream --level info --predicate 'subsystem == "dev.foci"'

# End-to-end tests against real windows, see Tests/E2E/SCENARIOS.md. Stops your Foci meanwhile and starts it again.
# make e2e E2E_ARGS='-k A'
e2e:
	python3 Tests/E2E/e2e.py $(E2E_ARGS)

clean:
	rm -rf .build build Tests/E2E/Probe/.build
