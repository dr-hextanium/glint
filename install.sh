#!/bin/bash
# Copies build/Quickbar.app to /Applications. Run ./build.sh first.
set -euo pipefail
cd "$(dirname "$0")"

SOURCE=build/Quickbar.app
TARGET=/Applications/Quickbar.app
# Beside the target, so that the old app goes only when a good copy is there.
NEW=/Applications/.Quickbar-new.app
OLD=/Applications/.Quickbar-old.app

# True after this run put its copy in a place that was empty.
IS_FIRST=false

exists() { [ -e "$1" ] || [ -L "$1" ]; }

is_good() { codesign --verify --strict --deep "$1" 2>/dev/null; }

# Another app can have the same name.
is_ours() {
    local FOUND
    FOUND=$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist" 2>/dev/null) || FOUND=none
    [ "$FOUND" = page.abrar.quickbar ] && return
    echo "error: $1 is not this Quickbar (its identifier is $FOUND). Nothing was changed. Move it away first." >&2
    return 1
}

# By way of NEW, so that a half deleted app never has one of the other names.
remove() { rm -rf "$NEW" && mv "$1" "$NEW" && rm -rf "$NEW"; }

# Ends a swap, also one that an earlier run left behind: the old app comes back unless the new one is good.
finish_swap() {
    exists "$OLD" || return 0
    is_ours "$OLD" || return 1
    if exists "$TARGET"; then
        # The copy of this run can be too damaged to tell.
        [ "${1:-}" = placed ] || is_ours "$TARGET" || return 1
        if is_good "$TARGET"; then
            remove "$OLD"
            return
        fi
        remove "$TARGET" || return 1
    fi
    mv "$OLD" "$TARGET" || { echo "error: the old app is still in $OLD. Move it to $TARGET." >&2; return 1; }
}

clean_up() {
    trap '' INT TERM HUP
    finish_swap placed || true
    if $IS_FIRST && exists "$TARGET" && ! is_good "$TARGET"; then rm -rf "$TARGET"; fi
    rm -rf "$NEW"
}

# Before every other check, so that the old app is back whatever they say. Not to be interrupted.
trap '' INT TERM HUP
finish_swap
trap clean_up EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [ ! -d "$SOURCE" ]; then
    echo "error: there is no $SOURCE. Run ./build.sh first." >&2
    exit 1
fi

refuse_if_running() {
    if pgrep -x Quickbar >/dev/null; then
        echo "error: Quickbar is running. Quit it first: type \"settings\" in the bar, then Quit Quickbar." >&2
        exit 1
    fi
}
refuse_if_running
if exists "$TARGET"; then is_ours "$TARGET"; fi

rm -rf "$NEW"
ditto "$SOURCE" "$NEW"
codesign --verify --strict --deep "$NEW"
SIGNATURE=$(codesign -d --verbose=2 "$NEW" 2>&1)
if ! grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\(([a-z-]+,)*runtime[,)]' <<<"$SIGNATURE"; then
    echo "error: $SOURCE was signed without the hardened runtime. Run ./build.sh again." >&2
    exit 1
fi
refuse_if_running
if exists "$TARGET"; then mv "$TARGET" "$OLD"; else IS_FIRST=true; fi
mv "$NEW" "$TARGET"
codesign --verify --strict --deep "$TARGET"
echo "Installed $TARGET"
echo "Open it with: open $TARGET"
