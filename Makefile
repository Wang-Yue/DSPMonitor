# Build Mode: release or debug
MODE ?= release

ifeq ($(MODE),release)
	SWIFT_FLAGS = -c release
	BUILD_DIR = release
	CMAKE_BUILD_TYPE = Release
else
	SWIFT_FLAGS = -c debug
	BUILD_DIR = debug
	CMAKE_BUILD_TYPE = Debug
endif

UNAME_S := $(shell uname -s)

# Local builds are tuned for this machine's CPU; GitHub Actions builds stay
# portable, since what they build is published. NATIVE=0 or 1 overrides.
# UNIVERSAL=1 builds a macOS universal binary (arm64 + x86_64) and forces NATIVE=0.
UNIVERSAL ?= 0
ifeq ($(UNIVERSAL),1)
	NATIVE = 0
else ifeq ($(GITHUB_ACTIONS),true)
	NATIVE ?= 0
else
	NATIVE ?= 1
endif
ifeq ($(NATIVE),1)
	SWIFT_NATIVE_FLAGS = -Xswiftc -target-cpu -Xswiftc native -Xcc -march=native
endif

# Build jobs for the control app: the threads this machine lets us use.
JOBS ?= $(shell nproc 2>/dev/null || sysctl -n hw.logicalcpu 2>/dev/null || echo 1)

# App / Binary Metadata
ifeq ($(UNAME_S),Darwin)
	APP_NAME = DSPMonitor
	APP_BUNDLE = $(APP_NAME).app
	CONTENTS = $(APP_BUNDLE)/Contents
	MACOS = $(CONTENTS)/MacOS
	RESOURCES = $(CONTENTS)/Resources
ifeq ($(UNIVERSAL),1)
	SWIFT_ARCH_FLAGS = --arch arm64 --arch x86_64
	EXECUTABLE := $(shell swift build $(SWIFT_FLAGS) $(SWIFT_ARCH_FLAGS) --show-bin-path)/$(APP_NAME)
else
	EXECUTABLE = .build/$(BUILD_DIR)/$(APP_NAME)
endif
else
	APP_NAME = dspmonitor
	EXECUTABLE = .build/$(BUILD_DIR)/$(APP_NAME)
	PREFIX ?= $(HOME)/.local
	BINDIR ?= $(PREFIX)/bin
	SYSTEMD_USER_DIR ?= $(HOME)/.config/systemd/user
	CONFIG_DIR ?= $(if $(XDG_CONFIG_HOME),$(XDG_CONFIG_HOME),$(HOME)/.config)/dspmonitor
	# The Qt control app (gui/); GUI=0 leaves it out of build and install.
	GUI ?= 1
	GUI_BUILD_DIR = .build/gui
endif

# Tools
SWIFT := swift
CMAKE ?= cmake
SWIFT_SRCS := $(shell find Sources -type f -name "*.swift")

.PHONY: all build app gui run clean install help test bench

# Default target
ifeq ($(UNAME_S),Darwin)
all: app
else
all: build
endif

# Build Swift application / daemon
$(EXECUTABLE): $(SWIFT_SRCS) Package.swift
	@echo "🔨 Building $(APP_NAME) ($(MODE))..."
	$(SWIFT) build $(SWIFT_FLAGS) $(SWIFT_ARCH_FLAGS) $(SWIFT_NATIVE_FLAGS)

## build: Build the binary with incremental tracking (and on Linux the control app)
ifeq ($(UNAME_S),Darwin)
build: $(EXECUTABLE)
else
build: $(EXECUTABLE) $(if $(filter 1,$(GUI)),gui)
endif
build:
	@echo ""
	@echo "✅ Build Complete!"
	@echo "📍 Binary location: $(EXECUTABLE)"

ifeq ($(UNAME_S),Darwin)
## app: Build and package as a macOS Application (.app)
app: build
	@echo "📦 Packaging as $(APP_BUNDLE)..."
	@mkdir -p $(MACOS)
	@mkdir -p $(RESOURCES)
	@cp $(EXECUTABLE) $(MACOS)/
	@echo "📄 Copying Info.plist..."
	@cp packaging/macos/Info.plist $(CONTENTS)/
	@if [ -f "packaging/macos/AppIcon.icns" ]; then \
		echo "🖼️  Copying AppIcon.icns..."; \
		cp packaging/macos/AppIcon.icns $(RESOURCES)/; \
	fi
	@echo "✍️  Signing application..."
	@if [ -f "packaging/macos/entitlements.plist" ]; then \
		codesign --force --options runtime --entitlements packaging/macos/entitlements.plist --sign - $(APP_BUNDLE); \
	else \
		codesign --force --sign - $(APP_BUNDLE); \
	fi
	@echo "✅ App bundle created at $(APP_BUNDLE)"

## install: Install the app to /Applications/
install: app
	@echo "📦 Installing $(APP_BUNDLE) to /Applications/..."
	cp -R $(APP_BUNDLE) /Applications/
	@echo "✅ Installed!"

## run: Build the application package and run it
run: app
	@echo "🚀 Running $(APP_NAME)..."
	open $(APP_BUNDLE)
else
## gui: Build the control app (Qt 6, CMake)
gui:
	@echo "🔨 Building the control app ($(MODE))..."
	@$(CMAKE) -S gui -B $(GUI_BUILD_DIR) -DCMAKE_BUILD_TYPE=$(CMAKE_BUILD_TYPE) -DNATIVE_ARCH=$(if $(filter 1,$(NATIVE)),ON,OFF) || { \
		echo "❌ The control app needs CMake and Qt 6, e.g. sudo apt install cmake qt6-base-dev qt6-multimedia-dev"; \
		echo "   or build without it: make GUI=0"; \
		exit 1; }
	$(CMAKE) --build $(GUI_BUILD_DIR) --parallel $(JOBS)

## install: Install dspmonitor, default config, systemd user services and the control app
install: build
	@echo "📦 Installing $(APP_NAME) to $(BINDIR)/..."
	install -Dm755 $(EXECUTABLE) $(BINDIR)/$(APP_NAME)
	@echo "📄 Installing systemd user service to $(SYSTEMD_USER_DIR)/dspmonitor.service..."
	install -Dm644 packaging/linux/dspmonitor.service $(SYSTEMD_USER_DIR)/dspmonitor.service
	install -Dm644 packaging/linux/dspmonitor@.service $(SYSTEMD_USER_DIR)/dspmonitor@.service
ifeq ($(GUI),1)
	@echo "📦 Installing the control app to $(PREFIX)/bin/dspmonitor-gui and its menu entry..."
	$(CMAKE) --install $(GUI_BUILD_DIR) --prefix $(PREFIX)
	@update-desktop-database "$(PREFIX)/share/applications" 2>/dev/null || true
endif
	@if [ ! -f "$(CONFIG_DIR)/config.json" ]; then \
		echo "⚙️  Installing default DSP config to $(CONFIG_DIR)/config.json..."; \
		install -Dm644 packaging/config.json $(CONFIG_DIR)/config.json; \
	else \
		echo "⚙️  Keeping existing config at $(CONFIG_DIR)/config.json"; \
	fi
	@echo "🔄 Configuring systemd user service..."
	@if systemctl --user daemon-reload 2>/dev/null; then \
		systemctl --user enable --now dspmonitor.service; \
		echo "✅ Installed and started dspmonitor.service!"; \
	else \
		echo "⚠️  Could not contact systemd user session; run manually after login:"; \
		echo "   systemctl --user daemon-reload && systemctl --user enable --now dspmonitor.service"; \
	fi

## run: Build and run dspmonitor in the foreground
run: build
	$(EXECUTABLE)
endif

## test: Run the Swift test suite
test:
	@echo "🧪 Running Swift tests..."
	$(SWIFT) test $(SWIFT_NATIVE_FLAGS)

## bench: Run filter benchmarks in release mode
bench:
	@echo "⏱️  Running Filter benchmarks in release mode..."
	cargo build --release --manifest-path Tests/RustHarnesses/Cargo.toml
	$(SWIFT) run -c release $(SWIFT_NATIVE_FLAGS) DSPBenchmark

## clean: Remove all build artifacts
clean:
	@echo "🧹 Cleaning up..."
	rm -rf .build
ifeq ($(UNAME_S),Darwin)
	rm -rf $(APP_BUNDLE)
endif
	@echo "✨ Cleaned!"

## help: Show this help message
help:
	@echo "Usage: make [target] [MODE=release|debug] [NATIVE=0|1] [JOBS=n]"
	@echo ""
	@echo "Targets:"
	@sed -n 's/^##//p' Makefile | column -t -s ':' |  sed -e 's/^/ /'
