#!/bin/bash
# Tests install.sh on a copy whose paths point into a temporary folder. Touches nothing outside it.
set -euo pipefail
cd "$(dirname "$0")/.."

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
APPS="$ROOT/Applications"
TARGET="$APPS/Quickbar.app"
OLD="$APPS/.Quickbar-old.app"
mkdir -p "$APPS" "$ROOT/build" "$ROOT/bin"
sed "s#/Applications#$APPS#g" install.sh > "$ROOT/install.sh"
if sed "s#$APPS##g" "$ROOT/install.sh" | grep -q "/Applications"; then
    echo "error: the copy still points to /Applications" >&2
    exit 1
fi

# The owner's Quickbar may be running.
printf '#!/bin/bash\n[ -n "${RUNNING:-}" ]\n' > "$ROOT/bin/pgrep"
# Does what the test wants at the call to mv with this number.
cat > "$ROOT/bin/mv" <<'MV'
#!/bin/bash
CALL=$(($(cat "$COUNT") + 1))
echo "$CALL" > "$COUNT"
if [ "$CALL" = "$AT" ]; then
    case "$WHAT" in
        fail) exit 1 ;;
        break) /bin/mv "$@" && echo x >> "$2/Contents/MacOS/Quickbar"; exit ;;
        wreck) /bin/mv "$@" && rm "$2/Contents/Info.plist"; exit ;;
        *) kill -"$WHAT" "$PPID"; exit 1 ;;
    esac
fi
exec /bin/mv "$@"
MV
chmod +x "$ROOT/bin/"*

make_app() { # path, version, identifier
    rm -rf "$1"
    mkdir -p "$1/Contents/MacOS"
    cp /usr/bin/true "$1/Contents/MacOS/Quickbar"
    plutil -create xml1 "$1/Contents/Info.plist"
    plutil -insert CFBundleExecutable -string Quickbar "$1/Contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "${3:-page.abrar.quickbar}" "$1/Contents/Info.plist"
    plutil -insert CFBundleShortVersionString -string "$2" "$1/Contents/Info.plist"
    codesign --force --options runtime --sign - "$1" 2>/dev/null
}

install() { # what happens, at which call to mv
    echo 0 > "$ROOT/count"
    PATH="$ROOT/bin:$PATH" WHAT=$1 AT=$2 COUNT="$ROOT/count" bash "$ROOT/install.sh" >"$ROOT/output" 2>&1
}

refused() { # name, text of the message, and what install takes
    local NAME=$1 TEXT=$2
    shift 2
    if install "$@"; then
        echo "FAILED: $NAME: was not refused"
        FAILED=1
    elif ! grep -q "$TEXT" "$ROOT/output"; then
        echo "FAILED: $NAME: said $(cat "$ROOT/output")"
        FAILED=1
    fi
}

version() { plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist" 2>/dev/null || echo none; }

expect_all() { # name, version of the app, version of the old app
    if [ "$(version "$TARGET") $(version "$OLD")" = "$2 $3" ]; then
        echo "ok: $1"
    else
        echo "FAILED: $1: found $(version "$TARGET") and $(version "$OLD"), expected $2 and $3"
        FAILED=1
    fi
}

FAILED=0
expect() { # name, version
    local FOUND
    FOUND=$(version "$TARGET")
    if [ "$FOUND" = "$2" ] && codesign --verify --strict "$TARGET" 2>/dev/null \
        && [ "$(ls -A "$APPS")" = "Quickbar.app" ]; then
        echo "ok: $1"
    else
        echo "FAILED: $1: found $FOUND, expected $2, in the folder: $(ls -A "$APPS" | tr '\n' ' ')"
        FAILED=1
    fi
}

make_app "$ROOT/build/Quickbar.app" new
codesign --force --sign - "$ROOT/build/Quickbar.app" 2>/dev/null
refused "not hardened" "without the hardened runtime" none 0
if [ -z "$(ls -A "$APPS")" ]; then echo "ok: a build that is not hardened"; else echo "FAILED: it was installed"; FAILED=1; fi

make_app "$ROOT/build/Quickbar.app" new
install none 0 && expect "first install" new

for WHAT in break wreck; do
    rm -rf "$TARGET"
    if install "$WHAT" 1; then echo "FAILED: a damaged copy was not reported"; FAILED=1; fi
    if [ -z "$(ls -A "$APPS")" ]; then
        echo "ok: first install, $WHAT while moving"
    else
        echo "FAILED: first install, $WHAT while moving, left: $(ls -A "$APPS" | tr '\n' ' ')"
        FAILED=1
    fi
done

make_app "$TARGET" other com.example.quickbar
refused "another app" "is not this Quickbar" none 0
expect "another app with this name stays" other
rm -rf "$TARGET"
mkdir "$TARGET"
refused "a folder" "is not this Quickbar" none 0
if [ -d "$TARGET" ]; then echo "ok: a folder with this name stays"; else echo "FAILED: a folder was removed"; FAILED=1; fi
rm -rf "$TARGET"

make_app "$OLD" other com.example.quickbar
refused "another old app" "is not this Quickbar" none 0
expect_all "another old app is not restored" none other
make_app "$TARGET" old
refused "another old app beside the app" "is not this Quickbar" none 0
expect_all "another old app is not deleted" old other
make_app "$OLD" old
make_app "$TARGET" other com.example.quickbar
refused "another app beside the old one" "is not this Quickbar" none 0
expect_all "another app beside the old one stays" other old
rm -rf "$TARGET" "$OLD"

# What a crash between the two moves leaves.
make_app "$OLD" old
/bin/mv "$ROOT/build" "$ROOT/away"
refused "no build" "Run ./build.sh first" none 0
/bin/mv "$ROOT/away" "$ROOT/build"
expect "recovers without a build" old
rm -rf "$TARGET"
make_app "$OLD" old
RUNNING=1 refused "running" "Quickbar is running" none 0
expect "recovers while Quickbar runs" old

for AT in 1 2; do
    for WHAT in fail INT TERM HUP; do
        make_app "$TARGET" old
        if install "$WHAT" "$AT"; then echo "FAILED: $WHAT at $AT was not reported"; FAILED=1; fi
        expect "$WHAT at move $AT" old
    done
    # Nothing can clean up after this one, so the next run has to. It fails too, and leaves the old app.
    make_app "$TARGET" old
    install KILL "$AT" || true
    /bin/mv "$ROOT/build" "$ROOT/away"
    mkdir -p "$ROOT/build/Quickbar.app"
    install none 0 || true
    rm -rf "$ROOT/build"
    /bin/mv "$ROOT/away" "$ROOT/build"
    expect "killed at move $AT, then a failed run" old
done

make_app "$TARGET" old
if install break 2; then echo "FAILED: a damaged copy was not reported"; FAILED=1; fi
expect "copy damaged while moving" old
make_app "$TARGET" old
if install wreck 2; then echo "FAILED: a wrecked copy was not reported"; FAILED=1; fi
expect "copy wrecked while moving" old
make_app "$TARGET" old
install none 0 && expect "update" new
exit $FAILED
