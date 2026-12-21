#!/bin/bash
# Helium Profile Switcher for macOS: install or update.
#
# From GitHub:
#   curl -fsSL https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/macos/install.sh | bash
# From a clone:
#   bash macos/install.sh
#
# Builds the app from source with swiftc (Xcode Command Line Tools), installs it to
# ~/Applications/HeliumProfileSwitcher.app, starts it through launchd and makes it start at login.
# No admin rights needed. Nothing is written into Helium's own folders.
#
# Environment:
#   HPS_SIGN_IDENTITY  code-signing identity to use ("-" forces ad-hoc). Default: the first
#                      "Apple Development" identity in your keychain, otherwise ad-hoc.
#   HPS_ARCHIVE_URL    source archive to build from when not run from a clone (e.g. a fork).

set -euo pipefail

REPO="imvincz/helium-profile-switcher"
ARCHIVE_URL="${HPS_ARCHIVE_URL:-https://github.com/$REPO/archive/refs/heads/main.tar.gz}"
APP_NAME="HeliumProfileSwitcher"
BUNDLE_ID="io.github.imvincz.HeliumProfileSwitcher"
LABEL="$BUNDLE_ID"
APP="$HOME/Applications/$APP_NAME.app"
EXE="$APP/Contents/MacOS/$APP_NAME"
SUPPORT="$HOME/Library/Application Support/$APP_NAME"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/$APP_NAME.log"
DOMAIN="gui/$(id -u)"

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Everything runs inside main(), so with `curl ... | bash` the whole script is read before any
# command runs (and no command can swallow the rest of it from stdin).
main() {
    [ "$(uname -s)" = "Darwin" ] || die "this installer is for macOS."
    major="$(sw_vers -productVersion | cut -d. -f1)"
    [ "$major" -ge 13 ] || die "macOS 13 or newer is required."

    # Swift compiler. `xcode-select -p` fails quietly when no developer tools are installed
    # (unlike xcrun, which would pop up a dialog).
    if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
        say "The Swift compiler was not found. Install the Xcode Command Line Tools:"
        say ""
        say "    xcode-select --install"
        say ""
        say "then run this installer again."
        exit 1
    fi

    if [ ! -d "/Applications/Helium.app" ] && [ ! -d "$HOME/Applications/Helium.app" ]; then
        say "warning: Helium.app was not found in /Applications or ~/Applications. Install Helium first:"
        say "         https://github.com/imputnet/helium-macos/releases"
    fi

    WORK="$(mktemp -d "${TMPDIR:-/tmp}/helium-profile-switcher.XXXXXX")"
    trap 'rm -rf "$WORK"' EXIT

    # Source: next to this script when run from a clone, otherwise downloaded from GitHub.
    SCRIPT_DIR=""
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi
    if [ -n "$SCRIPT_DIR" ] && [ -d "$SCRIPT_DIR/src" ]; then
        SRC="$SCRIPT_DIR/src"
    else
        say "Downloading the source..."
        curl -fsSL "$ARCHIVE_URL" | tar -xz -C "$WORK"
        SRC="$(find "$WORK" -maxdepth 3 -type d -path "*/macos/src" | head -1 || true)"
        [ -n "$SRC" ] || die "the downloaded archive has no macos/src folder."
    fi

    say "Building..."
    BUILT="$WORK/$APP_NAME.app"
    mkdir -p "$BUILT/Contents/MacOS"
    xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
        -o "$BUILT/Contents/MacOS/$APP_NAME" "$SRC"/*.swift
    cat > "$BUILT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Helium Profile Switcher</string>
  <key>CFBundleDisplayName</key><string>Helium Profile Switcher</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

    # Signing. macOS ties the Accessibility permission to the app's code signature. An ad-hoc
    # signature changes with every build, so after an update macOS asks for the permission again.
    # A certificate identity (any free Apple Development certificate from Xcode) keeps it.
    IDENTITY="${HPS_SIGN_IDENTITY:-}"
    if [ -z "$IDENTITY" ]; then
        IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
            | sed -n 's/^ *[0-9][0-9]*) \([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' | head -1 || true)"
    fi
    ADHOC=0
    if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ] \
        || ! codesign --force --options runtime --identifier "$BUNDLE_ID" --sign "$IDENTITY" "$BUILT" 2>/dev/null; then
        codesign --force --options runtime --identifier "$BUNDLE_ID" --sign - "$BUILT"
        ADHOC=1
    fi
    codesign --verify --strict "$BUILT"

    # Stop a running copy cleanly: it puts every tucked-away Helium window back before exiting.
    # launchctl bootout sends SIGTERM, which the switcher handles the same way as Quit. --quit (sent
    # by the fresh build, which surely knows it) covers a copy started outside launchd.
    say "Stopping the running copy, if any..."
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    "$BUILT/Contents/MacOS/$APP_NAME" --quit >/dev/null 2>&1 || true
    if pgrep -f "^$EXE" >/dev/null 2>&1; then
        pkill -TERM -f "^$EXE" || true
        for _ in $(seq 1 50); do pgrep -f "^$EXE" >/dev/null 2>&1 || break; sleep 0.1; done
        # Last resort. A restarted switcher re-adopts any window this leaves tucked away.
        pkill -KILL -f "^$EXE" 2>/dev/null || true
    fi

    say "Installing to $APP..."
    mkdir -p "$HOME/Applications" "$SUPPORT" "$(dirname "$AGENT")" "$(dirname "$LOG")"
    rm -rf "$APP"
    ditto "$BUILT" "$APP"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

    if [ "$ADHOC" = 1 ]; then
        # The old permission entry no longer matches the new ad-hoc signature; drop it so macOS
        # shows a fresh prompt instead of a switch that looks on but does nothing.
        tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
    fi

    # Start at login, and restart after a crash (a normal Quit is not restarted).
    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$EXE</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
PLIST

    # Start it now through launchd, so it is not a child of this shell.
    launchctl bootstrap "$DOMAIN" "$AGENT" 2>/dev/null || launchctl kickstart "$DOMAIN/$LABEL"
    sleep 1
    pgrep -f "^$EXE" >/dev/null 2>&1 || die "the switcher did not start; see $LOG"

    say ""
    say "Helium Profile Switcher is installed and running (menu bar icon)."
    say "  While Helium is focused:  Ctrl+Option+Right / Left  = next / previous profile"
    say "                            Ctrl+Option+1..9          = jump to a profile"
    say "  Settings: $SUPPORT/config.json"
    say ""
    say "It needs Accessibility access: System Settings > Privacy & Security > Accessibility,"
    say "turn on \"Helium Profile Switcher\". It starts working as soon as that is on."
    if [ "$ADHOC" = 1 ]; then
        say "(Signed ad-hoc: after each update macOS asks for this permission again.)"
    fi
}

main "$@"
