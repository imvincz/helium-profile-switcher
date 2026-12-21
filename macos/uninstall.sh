#!/bin/bash
# Helium Profile Switcher for macOS: uninstall.
#
#   curl -fsSL https://raw.githubusercontent.com/imvincz/helium-profile-switcher/main/macos/uninstall.sh | bash
#
# Quits the switcher (which puts every tucked-away Helium window back), removes the login item
# and the Accessibility entry, and deletes the app, its settings and its log.

set -euo pipefail

APP_NAME="HeliumProfileSwitcher"
BUNDLE_ID="io.github.imvincz.HeliumProfileSwitcher"
LABEL="$BUNDLE_ID"
APP="$HOME/Applications/$APP_NAME.app"
EXE="$APP/Contents/MacOS/$APP_NAME"
SUPPORT="$HOME/Library/Application Support/$APP_NAME"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/$APP_NAME.log"

# Everything runs inside main(), so with `curl ... | bash` the whole script is read first.
main() {
    # SIGTERM from launchd is handled like Quit: tucked-away windows are put back first.
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    # A copy started outside launchd.
    if [ -x "$EXE" ] && pgrep -f "^$EXE" >/dev/null 2>&1; then
        "$EXE" --quit >/dev/null 2>&1 || true
    fi
    if pgrep -f "^$EXE" >/dev/null 2>&1; then
        pkill -TERM -f "^$EXE" || true
        for _ in $(seq 1 50); do pgrep -f "^$EXE" >/dev/null 2>&1 || break; sleep 0.1; done
        pkill -KILL -f "^$EXE" 2>/dev/null || true
    fi

    rm -f "$AGENT"
    rm -rf "$APP" "$SUPPORT"
    rm -f "$LOG" "$LOG.1"
    tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true

    printf '%s\n' "Helium Profile Switcher was removed."
}

main "$@"
