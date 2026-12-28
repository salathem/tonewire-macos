#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Checks the parts of an installer package: builds one with them, unpacks it, and lets its scripts run in a
# folder to throw away. Nothing is installed, the installer of macOS does not open, and the audio system is
# not touched.
#
#   Driver/Tests/package.sh <folder with Tonewire.driver>
setopt pipefail no_bg_nice
B=${1:A}
cd "$(dirname "$0")/.." || exit 1
NAME=Tonewire.driver
BUNDLE_ID=org.tonewire.driver
[ -d "$B/$NAME" ] || { echo "FAILED: $B/$NAME is missing"; exit 1; }
D="$B/package"
CASE="Building a package" OUT=
fail() { echo "FAILED in package.sh, \"$CASE\": $1"; echo "--- Output:"; echo "$OUT"; exit 1; }
same() { [ "$2" = "$3" ] || fail "$1 is \"$2\", not \"$3\""; }
chmod -R u+w "$D" 2> /dev/null
rm -rf "${D:?}" && mkdir -p "$D"/{root,scripts} || exit 1

# This is how an installer uses them. It names no signature, and it is thrown away.
ditto "$B/$NAME" "$D/root/$NAME" && cp package/install.sh "$D/scripts/postinstall" || fail "Copying"
cp package/restart-audio.sh "$D/scripts/" && chmod 755 "$D/scripts/postinstall" || fail "Copying"
OUT=$(pkgbuild --quiet --root "$D/root" --component-plist package/component.plist --ownership recommended \
    --install-location /Library/Audio/Plug-Ins/HAL --scripts "$D/scripts" --identifier $BUNDLE_ID \
    --version 1 "$D/install.pkg" 2>&1) || fail "pkgbuild"
OUT=$(pkgutil --expand-full "$D/install.pkg" "$D/unpacked" 2>&1) || fail "It cannot be unpacked"
info() { xmllint --xpath "$1" "$D/unpacked/PackageInfo" 2> /dev/null; }
same "The place" "$(info 'string(/pkg-info/@install-location)')" /Library/Audio/Plug-Ins/HAL
same "The user" "$(info 'string(/pkg-info/@auth)')" root
same "The bundle" "$(info 'string(/pkg-info/bundle/@path)')" "./$NAME"
same "The replaced one" "$(info 'string(/pkg-info/upgrade-bundle/bundle/@id)')" $BUNDLE_ID
same "The number of bundles that may move" "$(info 'count(/pkg-info/relocate/*)')" 0
same "The number of versions that are compared" "$(info 'count(/pkg-info/bundle-version/*)')" 0
diff -r "$B/$NAME" "$D/unpacked/Payload/$NAME" > /dev/null || fail "It contains another driver"
codesign --verify --strict "$D/unpacked/Payload/$NAME" || fail "The signature does not survive the package"
OTHERS=$(lsbom -p MUGf "$D/unpacked/Bom" | grep -v $'\troot\twheel\t')
[ -z "$OTHERS" ] || fail "Files that do not belong to root: $OTHERS"
echo "ok: a package with component.plist: place, owner and contents"

# The scripts, with a folder instead of a volume. Only the three lines that touch the audio system are
# replaced.
CASE="The scripts"
S="$D/try" V="$D/A volume with spaces"
HAL="$V/Library/Audio/Plug-Ins/HAL"
TOUCH='^(audio_number\(\)|audio_end\(\)|ROUNDS=)'
mkdir -p "$S" && cp package/{install,remove}.sh "$S/" || fail "Copying"
[ "$(grep -cE "$TOUCH" package/restart-audio.sh)" -eq 3 ] || fail "The lines that are replaced look different"
cat > "$S/restart-audio.sh" <<'TRY'
audio_number() { cat "$TRY/number" 2> /dev/null; }
audio_end() {
    echo "$1" >> "$TRY/signals"
    grep -qx "$1" "$TRY/ignored" 2> /dev/null || echo $(( $(audio_number) + 1 )) > "$TRY/number"
}
ROUNDS=2
TRY
grep -vE "$TOUCH" package/restart-audio.sh >> "$S/restart-audio.sh"
SYSTEM=$(cat "$S"/*.sh | grep -v '^ *#' | grep -E 'killall|pkill|pgrep|launchctl|sudo|/usr/|osascript|curl')
[ -z "$SYSTEM" ] || fail "A command may touch the real system: $SYSTEM"
# Without a volume the script would mean the real one. So that is never tried, only read: it must stop before
# anything.
same "The first command" "$(grep -v '^#' package/remove.sh | grep -m1 .)" '[ -d "$3" ] || exit 1'

N=0
begin() {
    CASE=$1; chmod -R u+w "$V" 2> /dev/null; rm -rf "${V:?}"
    mkdir -p "$HAL/Another.driver" "$HAL/$NAME/Contents"
    echo "do not touch" > "$HAL/Another.driver/File"; echo there > "$HAL/$NAME/Contents/File"
    echo 100 > "$V/number"
}
# With the words that macOS gives to such a script: package, place, volume, system volume.
run() {   # script, expected exit, expected signals
    OUT=$(TRY="$V" "$S/$1.sh" "/somewhere/$1.pkg" "$HAL" "$V" / 2>&1); local code=$?
    [ $code -eq $2 ] || fail "Exit $code, not $2"
    same "The signals" "$(cat "$V/signals" 2> /dev/null | xargs)" "$3"
    [ "$(cat "$HAL/Another.driver/File")" = "do not touch" ] || fail "Another driver has changed"
    same "The rest" "$(ls -A "$HAL" | grep -vxF $NAME)" Another.driver
    N=$(( N + 1 ))
}
none() { rm -rf "${HAL:?}/${NAME:?}"; }
gone() { [ ! -e "$HAL/$NAME" ] && [ ! -L "$HAL/$NAME" ] || fail "The driver is still there"; }
there() { [ "$(cat "$HAL/$NAME/Contents/File")" = there ] || fail "The driver is gone"; }
begin "install"; run install 0 TERM; there
begin "install, the polite request does not help"; echo TERM > "$V/ignored"; run install 0 "TERM KILL"; there
begin "install, it hangs"; printf 'TERM\nKILL\n' > "$V/ignored"; run install 1 "TERM KILL"; there
begin "install, it is not running"; rm "$V/number"; run install 0 ""; there
begin "remove"; run remove 0 TERM; gone
begin "remove, not there"; none; run remove 0 ""
begin "remove, it hangs"; printf 'TERM\nKILL\n' > "$V/ignored"; run remove 1 "TERM KILL"; gone
begin "remove does not work"; chmod 555 "$HAL"; run remove 1 ""; chmod 755 "$HAL"
begin "remove, only a link"; none; mkdir "$V/elsewhere"; echo there > "$V/elsewhere/File"
ln -s "$V/elsewhere" "$HAL/$NAME"; run remove 0 TERM; gone
[ -f "$V/elsewhere/File" ] || fail "It has deleted what is behind the link"
chmod -R u+w "$D"; rm -rf "${D:?}"
echo "ok: the scripts for installing and removing, $N cases"
