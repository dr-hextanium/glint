#!/bin/bash
# Tests which identity build.sh signs with, and what it refuses. Works on a copy with made-up identities and a dummy
# program that is never run. Touches nothing outside a temporary folder.
set -euo pipefail
cd "$(dirname "$0")/.."

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/bin" "$ROOT/products/Quickbar_QuickbarCore.bundle/Contents/Resources"
cp -R build.sh VERSION Resources "$ROOT/"
cp /usr/bin/true "$ROOT/products/Quickbar"
DATA="$ROOT/products/Quickbar_QuickbarCore.bundle/Contents/Resources"
for NAME in emoji.json places.txt; do echo x > "$DATA/$NAME"; done

ONE=1111111111111111111111111111111111111111
TWO=2222222222222222222222222222222222222222
SAME=3333333333333333333333333333333333333333
LINE1="  1) $ONE \"Maker: Own (AAA)\""
LINE2="  2) $TWO \"Maker: Employer (BBB)\""
LINE3="  3) $SAME \"Maker: Own (AAA)\""

cat > "$ROOT/bin/security" <<'STUB'
#!/bin/bash
[ -z "$IDENTITIES" ] || echo "$IDENTITIES"
echo "     x valid identities found"
STUB
cat > "$ROOT/bin/swift" <<'STUB'
#!/bin/bash
case "$*" in *--show-bin-path*) echo "$PRODUCTS" ;; esac
STUB
# Notes the identity, and signs ad hoc. WEAKEN takes away what the test wants.
cat > "$ROOT/bin/codesign" <<'STUB'
#!/bin/bash
ARGS=()
case " $* " in *" --sign "*) SIGNS=true ;; *) SIGNS=false ;; esac
while [ $# -gt 0 ]; do
    case "$1" in
        --sign) echo "$2" > "$SIGNED"; ARGS+=(--sign -); shift ;;
        --options) [ "$WEAKEN" = runtime ] || ARGS+=("$1" "$2"); shift ;;
        --entitlements)
            if [ "$WEAKEN" = debug ] && $SIGNS; then ARGS+=("$1" "$DEBUG"); else ARGS+=("$1" "$2"); fi
            shift ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done
exec /usr/bin/codesign "${ARGS[@]}"
STUB
chmod +x "$ROOT/bin/"*
plutil -create xml1 "$ROOT/debug.plist"
plutil -insert 'com\.apple\.security\.automation\.apple-events' -bool true "$ROOT/debug.plist"
plutil -insert 'com\.apple\.security\.get-task-allow' -bool true "$ROOT/debug.plist"

FAILED=0
WEAKEN=
APP="$ROOT/build/Quickbar.app"

build() { # the identities, then the arguments of build.sh
    local FOUND=$1
    shift
    rm -f "$ROOT/signed"
    PATH="$ROOT/bin:$PATH" IDENTITIES=$FOUND PRODUCTS="$ROOT/products" SIGNED="$ROOT/signed" WEAKEN=$WEAKEN \
        DEBUG="$ROOT/debug.plist" bash "$ROOT/build.sh" "$@" >"$ROOT/output" 2>&1
}

wrong() {
    echo "FAILED: $1: $(cat "$ROOT/output")"
    FAILED=1
}

signs() { # name, identity, text of the output, then what build takes
    local NAME=$1 EXPECTED=$2 TEXT=$3
    shift 3
    build "$@" && [ "$(cat "$ROOT/signed")" = "$EXPECTED" ] && grep -qF -- "$TEXT" "$ROOT/output" || wrong "$NAME"
}

refuses() { # name, text of the message, then what build takes
    local NAME=$1 TEXT=$2
    shift 2
    if build "$@" || ! grep -qF -- "$TEXT" "$ROOT/output"; then wrong "$NAME"; fi
}

unsigned() { [ ! -e "$ROOT/signed" ] || wrong "$1: something was signed"; }

BOTH="$LINE1
$LINE2"
TWINS="$LINE1
$LINE3"
signs "one identity" "$ONE" "Maker: Own (AAA)" "$LINE1"
signs "one identity in two keychains" "$ONE" "Maker: Own (AAA)" "$LINE1
$LINE1"
signs "ad hoc" - "Signed ad hoc" "$BOTH" --adhoc
refuses "no identity" "no code signing identity" ""
refuses "several" "Maker: Employer (BBB)" "$BOTH"
unsigned "several"
signs "by name" "$TWO" "Maker: Employer (BBB)" "$BOTH" --identity "Maker: Employer (BBB)"
signs "by hash" "$TWO" "Maker: Employer (BBB)" "$BOTH" --identity "$TWO"
refuses "part of a name" "no valid identity" "$BOTH" --identity Maker
refuses "unknown, though there is one" "no valid identity" "$LINE1" --identity "$TWO"
refuses "a name that two have" "$SAME" "$TWINS" --identity "Maker: Own (AAA)"
signs "one of two with a name" "$SAME" "Maker: Own (AAA)" "$TWINS" --identity "$SAME"
refuses "no value" "usage:" "$LINE1" --identity
refuses "an empty value" "usage:" "$LINE1" --identity ""
refuses "both options" "usage:" "$LINE1" --adhoc --identity "$ONE"
refuses "an unknown option" "usage:" "$LINE1" --other

echo "$ONE" > "$ROOT/.signing-identity"
signs "from the file" "$ONE" "Maker: Own (AAA)" "$BOTH"
signs "the option before the file" "$TWO" "Maker: Employer (BBB)" "$BOTH" --identity "$TWO"
printf 'Maker: Employer (BBB)' > "$ROOT/.signing-identity"
signs "from a file without a line end" "$TWO" "Maker: Employer (BBB)" "$BOTH"
refuses "a file that does not fit" "no valid identity" "$LINE1"
: > "$ROOT/.signing-identity"
refuses "an empty file" "exactly one line" "$LINE1"
printf '%s\n%s\n' "$ONE" "$TWO" > "$ROOT/.signing-identity"
refuses "a file with two lines" "exactly one line" "$BOTH"
rm "$ROOT/.signing-identity"

# What was signed. The dummy is not started.
for OPTION in "" --adhoc; do
    build "$LINE1" $OPTION || wrong "build $OPTION"
    [[ "$(codesign -d --verbose=2 "$APP" 2>&1)" =~ flags=[^[:space:]]*runtime ]] || wrong "runtime $OPTION"
    [ "$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - -)" \
        = '{"com.apple.security.automation.apple-events":true}' ] || wrong "entitlements $OPTION"
done

gone() { [ ! -e "$APP" ] || wrong "$1: the bad app is still there"; }
WEAKEN=runtime
refuses "no hardened runtime" "hardened runtime" "$LINE1"
gone "no hardened runtime"
WEAKEN=debug
refuses "get-task-allow" "get-task-allow" "$LINE1" --adhoc
gone "get-task-allow"
WEAKEN=

for NAME in emoji.json places.txt; do
    mv "$DATA/$NAME" "$ROOT/kept"
    refuses "no $NAME" "$NAME" "$LINE1"
    unsigned "no $NAME"
    gone "no $NAME"
    mv "$ROOT/kept" "$DATA/$NAME"
done
mv "$ROOT/products/Quickbar_QuickbarCore.bundle" "$ROOT/kept"
refuses "no bundle" "emoji.json" "$LINE1"
mv "$ROOT/kept" "$ROOT/products/Quickbar_QuickbarCore.bundle"

echo "/Users/somebody/secret" >> "$DATA/places.txt"
refuses "a home path" "/Users/" "$LINE1"
gone "a home path"

[ "$FAILED" = 0 ] && echo "All tests of build.sh passed."
exit "$FAILED"
