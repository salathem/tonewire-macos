#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 The Tonewire authors

# Builds the sound card "Tonewire" and signs it for this Mac only. Installs nothing and needs no password.
#
#   Driver/build.sh <folder>        puts "Tonewire.driver" there
#
# These settings are only for tests, and such a driver must never be installed:
#   TONEWIRE_SANITIZE        build with a sanitizer, for example "thread"
#   TONEWIRE_GAP_MS          so long the card stays away when it gets a new name
#   TONEWIRE_KEY_MS          so long a key or a name for the shared memory is worth something
#   TONEWIRE_TRUSTS_ITSELF   the program that has loaded the driver gets its sound like our app
setopt pipefail
fail() { echo "FAILED: $1"; exit 1; }
[ $# -eq 1 ] && [ -n "$1" ] || { sed -n '5,13p' "$0"; exit 1; }
mkdir -p "$1" || fail "The folder cannot be made"
B=${1:A}
cd "$(dirname "$0")" || exit 1
NAME=Tonewire.driver
BUNDLE_ID=org.tonewire.driver
OLDEST=26.0

# The driver counts its own versions. Otherwise it would be outdated after every new app.
VERSION=$(sed -n 's/^#define VERSION "\([1-9][0-9]*\)"$/\1/p' TonewireDriver.c)
[ -n "$VERSION" ] || fail "There is no version in TonewireDriver.c"

STRICT=(-std=c17 -Wall -Wextra -Wconversion -Wshadow -Werror -mmacosx-version-min=$OLDEST)
KINDS=(arm64 x86_64)
[ -z "$TONEWIRE_GAP_MS" ] || STRICT+=("-DGAP_MS=$TONEWIRE_GAP_MS")
[ -z "$TONEWIRE_KEY_MS" ] || STRICT+=("-DKEY_MS=$TONEWIRE_KEY_MS")
[ -z "$TONEWIRE_TRUSTS_ITSELF" ] || STRICT+=(-DTRUSTS_ITSELF)
if [ -n "$TONEWIRE_SANITIZE" ]; then
    STRICT+=(-g -O1 "-fsanitize=$TONEWIRE_SANITIZE" -fno-sanitize-recover=all)
    KINDS=($(uname -m))
else
    STRICT+=(-O2)
fi

# Everything is built beside the old one and only swapped at the end. So a failure never leaves half a bundle.
NEW="$B/new"
rm -rf "$NEW" && mkdir -p "$NEW/$NAME/Contents/MacOS" || exit 1
PROGRAM="$NEW/$NAME/Contents/MacOS/TonewireDriver"
PLIST="$NEW/$NAME/Contents/Info.plist"

# -Wfunction-effects: nothing on the real-time path may be able to wait. Core Audio is left out on purpose.
xcrun --sdk macosx clang $STRICT -Wfunction-effects -fvisibility=hidden ${=${(j: :)KINDS/#/-arch }} \
    -bundle -framework CoreFoundation -framework Security TonewireDriver.c -o "$PROGRAM" || fail "It does not compile"
cp Info.plist "$PLIST" || exit 1
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $VERSION" \
    -c "Set :LSMinimumSystemVersion $OLDEST" "$PLIST" || fail "Info.plist"
# Hardened runtime is for programs, not for a bundle that another program loads.
codesign --force --sign - "$NEW/$NAME" 2> /dev/null || fail "It cannot be signed"

# Is it what it should be?
codesign --verify --strict "$NEW/$NAME" || fail "The signature is wrong"
[ "$(plutil -extract CFBundleIdentifier raw "$PLIST")" = $BUNDLE_ID ] || fail "Wrong bundle ID"
grep -q "^#define BUNDLE_ID \"$BUNDLE_ID\"\$" TonewireDriver.c || fail "The driver names another bundle ID"
BUILT=(${(oz)"$(lipo -archs "$PROGRAM")"})
[ "$BUILT" = "$KINDS" ] || fail "Wrong processors: $BUILT"
for kind in $KINDS; do
    [ "$(nm -arch $kind -gUj "$PROGRAM")" = _TonewireDriverFactory ] || fail "Not only the factory is visible"
done
if [ -z "$TONEWIRE_SANITIZE" ]; then
    MORE=$(otool -L "$PROGRAM" | grep '^	' | grep -vE '(CoreFoundation|Security)\.framework|/libSystem\.B\.dylib')
    [ -z "$MORE" ] || fail "The driver needs more than CoreFoundation, Security and the system: $MORE"
fi

rm -rf "${B:?}/$NAME" && mv "$NEW/$NAME" "$B/$NAME" && rm -rf "$NEW" || fail "It cannot be put there"
echo "built: $B/$NAME, version $VERSION, $BUILT"
