#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Builds Tonewire.app and signs it. Installs nothing, starts nothing and needs no password.
#
#   App/build.sh <folder>           puts "Tonewire.app" there, for all Macs
#   App/build.sh --demo <folder>    puts "Tonewire Demo.app" there, only for this Mac: with --demo it runs
#                                   without a sound card, a network and the settings of the user
#
# Settings:
#   TONEWIRE_IDENTITY   the certificate to sign with. Without it the app is signed for this Mac only
#   TONEWIRE_BUILD      the number of the build. Without it, the date and the time
#   TONEWIRE_SCRATCH    where the parts are built. Without it, in ".build" as always
setopt pipefail
fail() { echo "FAILED: $1"; exit 1; }
DEMO=
[ "$1" = --demo ] && { DEMO=1; shift; }
[ $# -eq 1 ] && [ -n "$1" ] || { sed -n '5,17p' "$0"; exit 1; }
mkdir -p "$1" || fail "The folder cannot be made"
B=${1:A}
cd "$(dirname "$0")/.." || exit 1
SCRATCH=${TONEWIRE_SCRATCH:-$PWD/.build}
NUMBER=${TONEWIRE_BUILD:-$(date +%Y%m%d.%H%M)}
IDENTITY=${TONEWIRE_IDENTITY:--}
BUNDLE_ID=org.tonewire.mac
OLDEST=26.0
NAME=Tonewire.app
KINDS=(arm64 x86_64)
CONFIGURATION=release
if [ -n "$DEMO" ]; then
    # Another ID, so that nobody ever takes it for the real one, not even macOS.
    NAME="Tonewire Demo.app"; BUNDLE_ID=org.tonewire.demo; CONFIGURATION=debug; KINDS=($(uname -m))
fi

# Everything is built beside the old one and only swapped at the end. So a failure never leaves half an app.
NEW="$B/new-app"
APP="$NEW/$NAME"
rm -rf "$NEW" && mkdir -p "$APP"/Contents/{MacOS,Resources,Library/LaunchAgents} || exit 1

PROGRAMS=()
for kind in $KINDS; do
    ARGUMENTS=(-c $CONFIGURATION --triple "$kind-apple-macosx$OLDEST" --scratch-path "$SCRATCH/$kind")
    ARGUMENTS+=(--product Tonewire)
    nice -n 12 swift build -j 3 $ARGUMENTS > "$NEW/$kind.log" 2>&1 || {
        grep -aE "error:" "$NEW/$kind.log" | sort -u | head -20
        fail "It does not compile for $kind"
    }
    FOLDER=$(swift build $ARGUMENTS --show-bin-path 2> /dev/null) || fail "Where is it?"
    cp "$FOLDER/Tonewire" "$NEW/$kind" || fail "There is no program for $kind"
    PROGRAMS+=("$NEW/$kind")
done
PROGRAM="$APP/Contents/MacOS/Tonewire"
lipo -create $PROGRAMS -output "$PROGRAM" || fail "The programs cannot be joined"
[ -n "$DEMO" ] || strip -Sx "$PROGRAM" 2> /dev/null || fail "strip"

PLIST="$APP/Contents/Info.plist"
cp App/Info.plist "$PLIST" && cp -R App/Resources/*.lproj "$APP/Contents/Resources/" \
    && cp App/org.tonewire.mac.agent.plist "$APP/Contents/Library/LaunchAgents/" || exit 1
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NUMBER" -c "Set :LSMinimumSystemVersion $OLDEST" \
    -c "Set :CFBundleIdentifier $BUNDLE_ID" "$PLIST" || fail "Info.plist"
[ -z "$DEMO" ] || rm -rf "$APP/Contents/Library"
# The icon comes from the folder "brand" of the project "tonewire". Change it there first.
swift App/Icon/render-icon.swift App/Icon "$NEW/icon" \
    && iconutil -c icns "$NEW/icon/Tonewire.iconset" -o "$APP/Contents/Resources/Tonewire.icns" || fail "The icon"

STAMP=(--timestamp)
[ "$IDENTITY" != - ] || STAMP=(--timestamp=none)
codesign --force --sign "$IDENTITY" $STAMP --options runtime --entitlements App/Tonewire.entitlements \
    "$APP" 2> "$NEW/sign.log" || { cat "$NEW/sign.log"; fail "It cannot be signed"; }

# Is it what it should be?
codesign --verify --strict --deep "$APP" || fail "The signature is wrong"
[[ "$(codesign -d --verbose=2 "$APP" 2>&1)" == *runtime* ]] || fail "It has no hardened runtime"
ALLOWED=$(codesign -d --entitlements - --xml "$APP" 2> /dev/null)
[[ "$ALLOWED" == *device.audio-input* ]] || fail "macOS would never let it take any sound"
[ "$(plutil -extract CFBundleIdentifier raw "$PLIST")" = $BUNDLE_ID ] || fail "Wrong bundle ID"
BUILT=(${(oz)"$(lipo -archs "$PROGRAM")"})
[ "$BUILT" = "$KINDS" ] || fail "Wrong processors: $BUILT"
for kind in $KINDS; do
    FROM=$(vtool -arch $kind -show-build "$PROGRAM" | awk '/minos/ { print $2 }')
    [ "$FROM" = $OLDEST ] || fail "For $kind it needs macOS $FROM"
done
MORE=$(otool -L "$PROGRAM" | grep '^	' | grep -vE '^	/(System/Library|usr/lib)/')
[ -z "$MORE" ] || fail "It needs more than the system: $MORE"
find "$APP" -name "*.plist" -o -name "*.strings" | while read -r file; do
    plutil -lint -s "$file" || fail "$file"
done || exit 1
if [ -z "$DEMO" ]; then
    # Nothing that only pretends may be in there.
    FOUND=$(strings -a "$PROGRAM" | grep -iE "pretended|^--demo$" | head -3)
    [ -z "$FOUND" ] || fail "The demo is still in it: $FOUND"
    AGENT="$APP/Contents/Library/LaunchAgents/org.tonewire.mac.agent.plist"
    [ -x "$APP/$(plutil -extract BundleProgram raw "$AGENT")" ] || fail "macOS could not start it at login"
fi

rm -rf "${B:?}/$NAME" && mv "$APP" "$B/$NAME" && rm -rf "$NEW" || fail "It cannot be put there"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$B/$NAME/Contents/Info.plist")
echo "built: $B/$NAME, $VERSION ($NUMBER), $BUILT"
