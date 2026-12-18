SUBMAKE := $(MAKE)
JOBS ?= $(shell nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)

.PHONY: target help init build-m1n1 build-installer release

target:
	@echo "targets: init, build-m1n1, build-installer, release"

help: target

init:
	git submodule update --init --recursive --depth 1

build-m1n1:
	@test -f m1n1/Makefile || { echo "ERROR: m1n1 submodule not initialized (run 'make init')" >&2; exit 1; }
	CARGO_NET_GIT_FETCH_WITH_CLI=true TOOLCHAIN= ARCH=aarch64-linux-gnu- RELEASE=1 CHAINLOADING=1 $(SUBMAKE) -C m1n1 -j"$(JOBS)"

build-installer:
	@test -x installer/scripts/build-local.sh || { echo "ERROR: installer submodule not initialized (run 'make init')" >&2; exit 1; }
	cd installer && ./scripts/build-local.sh

release: build-m1n1 build-installer
	@set -eu; \
	command -v gh >/dev/null 2>&1 || { echo "ERROR: gh CLI not found on PATH" >&2; exit 1; }; \
	test -f installer/releases/latest || { echo "ERROR: installer/releases/latest missing" >&2; exit 1; }; \
	VER="$$(tr -d '[:space:]' < installer/releases/latest)"; \
	case "$$VER" in ""|-*|*..*|*/*) echo "ERROR: invalid release version '$$VER'" >&2; exit 1 ;; esac; \
	printf '%s' "$$VER" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._+-]*$$' || { echo "ERROR: invalid release version '$$VER'" >&2; exit 1; }; \
	test -f "installer/releases/installer-$$VER.tar.gz" || { echo "ERROR: missing installer/releases/installer-$$VER.tar.gz" >&2; exit 1; }; \
	test -f "installer/releases/SHA256SUMS" || { echo "ERROR: missing installer/releases/SHA256SUMS" >&2; exit 1; }; \
	cd installer && gh release create "omnux-$$VER" "releases/installer-$$VER.tar.gz" "releases/SHA256SUMS" --title "Omnux installer $$VER" --generate-notes
