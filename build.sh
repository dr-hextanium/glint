#!/bin/bash
# Builds build/Quickbar.app, signed with a local signing identity, or ad hoc with --adhoc.
# With several identities, name one with --identity or in the file .signing-identity, which git ignores.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    echo "usage: ./build.sh [--adhoc | --identity <name or hash>]" >&2
    exit 2
}

WANTED=
IS_ADHOC=false
case "$#:${1:-}" in
    0:) ;;
    1:--adhoc) IS_ADHOC=true ;;
    2:--identity) WANTED=$2; [ -n "$WANTED" ] || usage ;;
    *) usage ;;
esac

# Sets IDENTITY. Never guesses: the wrong certificate would put somebody's name, such as an employer's, into the app.
choose_identity() {
    local FOUND MATCHES COUNT
    # A line of hash and name for each, once even if it is in two keychains.
    FOUND=$(security find-identity -v -p codesigning \
        | sed -nE 's/^ *[0-9]+\) ([0-9A-Fa-f]{40}) "(.*)".*$/\1 \2/p' | sort -u)
    if [ -z "$FOUND" ]; then
        echo "error: no code signing identity in the keychain. Create one, or run ./build.sh --adhoc." >&2
        exit 1
    fi
    if [ -z "$WANTED" ] && [ -e .signing-identity ]; then
        WANTED=$(cat .signing-identity)
        if [ -z "$WANTED" ] || [ "$(wc -l <<<"$WANTED")" -ne 1 ]; then
            echo "error: .signing-identity has to hold exactly one line, the name or hash of an identity." >&2
            exit 1
        fi
    fi
    MATCHES=$FOUND
    if [ -n "$WANTED" ]; then
        MATCHES=$(WANTED=$WANTED awk '{ name = substr($0, 42) }
            toupper($1) == toupper(ENVIRON["WANTED"]) || name == ENVIRON["WANTED"]' <<<"$FOUND")
        if [ -z "$MATCHES" ]; then
            printf 'error: no valid identity is called "%s". There are:\n%s\n' "$WANTED" "$FOUND" >&2
            exit 1
        fi
    fi
    COUNT=$(wc -l <<<"$MATCHES")
    if [ "$COUNT" -ne 1 ]; then
        printf 'error: several identities fit. Choose one with --identity <name or hash>:\n%s\n' "$MATCHES" >&2
        exit 1
    fi
    IDENTITY=${MATCHES%% *}
    echo "Signing as ${MATCHES#* }"
}

# Never ad hoc by itself: macOS treats every such build as a new app and drops its permissions.
if $IS_ADHOC; then IDENTITY=-; else choose_identity; fi

# The only place with the version.
VERSION=$(cat VERSION)
if ! [[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "error: VERSION has to hold a number such as 1.0 or 1.0.2." >&2
    exit 1
fi

APP=build/Quickbar.app

# A bad app must not be left for install.sh.
fail() {
    rm -rf "$APP"
    echo "error: $1" >&2
    exit 1
}

# Replacing an app while it runs breaks it.
refuse_if_running() {
    local BINARY="$APP/Contents/MacOS/Quickbar"
    if [ -e "$BINARY" ] && [ -n "$(lsof -a -c Quickbar -t -- "$BINARY" 2>/dev/null)" ]; then
        echo "error: Quickbar is running from $PWD/$APP. Quit it first: type \"settings\" in the bar, then Quit Quickbar." >&2
        exit 1
    fi
}
refuse_if_running

swift build --disable-keychain -c release --package-path . --product Quickbar
BIN=$(swift build --disable-keychain -c release --package-path . --show-bin-path)
# It can have been opened during the build.
refuse_if_running
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Quickbar" "$APP/Contents/MacOS/Quickbar"
# The debug symbols name every source file with its full path, which "strings" does not show.
strip -S "$APP/Contents/MacOS/Quickbar"

for BUNDLE in "$BIN"/*.bundle; do
    [ -e "$BUNDLE" ] || continue
    cp -R "$BUNDLE" "$APP/Contents/Resources/"
done

# Without them the app stops at launch.
for NAME in emoji.json places.txt; do
    [ -s "$APP/Contents/Resources/Quickbar_QuickbarCore.bundle/Contents/Resources/$NAME" ] \
        || fail "the build has no $NAME in Quickbar_QuickbarCore.bundle."
done

cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>page.abrar.quickbar</string>
    <key>CFBundleName</key><string>Quickbar</string>
    <key>CFBundleExecutable</key><string>Quickbar</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Quickbar asks Finder to show info windows and empty the Trash.</string>
</dict>
</plist>
PLIST

# It would tell everyone the name of the account and the folders it was built in.
for PLACE in /Users/ "$PWD/"; do
    if grep -rqaF -- "$PLACE" "$APP"; then fail "the app contains a path with $PLACE. Look for it with grep -a. A Swift toolchain in your home folder can cause this."; fi
done

# The hardened runtime keeps other programs from loading code into the app, which could then read the clipboard history
# and press keys. Its only exception is asking Finder.
codesign --force --timestamp=none --options runtime --entitlements Resources/Quickbar.entitlements \
    --sign "$IDENTITY" "$APP"
codesign --verify --strict --deep "$APP"
SIGNATURE=$(codesign -d --verbose=2 "$APP" 2>&1)
grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\(([a-z-]+,)*runtime[,)]' <<<"$SIGNATURE" \
    || fail "the app was signed without the hardened runtime."
RIGHTS=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - -) || RIGHTS=unreadable
# Exactly this one. Above all no get-task-allow, which lets every program take over the app.
[ "$RIGHTS" = '{"com.apple.security.automation.apple-events":true}' ] \
    || fail "the app has other entitlements than Resources/Quickbar.entitlements: $RIGHTS"
echo "Built $APP"
if $IS_ADHOC; then
    echo "Signed ad hoc: macOS will ask for Quickbar's permissions again after every build."
fi
