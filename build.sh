#!/bin/zsh
# Builds Widefield.app. Needs Xcode or its command line tools.
#
#   ./build.sh            for your own Mac
#   ./build.sh release    also makes Widefield-<version>.zip, without anyone's name in it, for sharing
#
# Set SIGN to one of your own certificates to keep macOS permissions between builds. Never share an app signed with an
# "Apple Development" certificate: it contains your Apple ID email address. A release is therefore always signed without one.
set -e
cd "${0:A:h}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
if [[ $1 == release ]]; then OUT=Release; SIGN=-; else OUT=.; fi
APP="$OUT/Widefield.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -whole-module-optimization -suppress-warnings -swift-version 5 -target arm64-apple-macos27.0 -parse-as-library \
    -file-prefix-map "$PWD=." -import-objc-header Source/VirtualScreen.h Source/*.swift -o "$APP/Contents/MacOS/Widefield"
strip -S -x "$APP/Contents/MacOS/Widefield" 2>/dev/null
cp Info.plist "$APP/Contents/"
cp Icon/AppIcon.icns LICENSE CREDITS.md "$APP/Contents/Resources/"
swift Icon/guide.swift "User guide.md" "$APP/Contents/Resources/User guide.html"
codesign --force --sign "${SIGN:--}" "$APP"
if [[ $1 == release ]]; then
    # Nothing personal may leave this Mac: no home folder, no email address, no certificate.
    if grep -rqaE "/Users/[a-z]|[A-Za-z0-9._]+@(gmail|icloud|me|outlook)\." "$APP"; then echo "Stopped: the app contains something personal"; exit 1; fi
    codesign -dvv "$APP" 2>&1 | grep -q "Signature=adhoc" || { echo "Stopped: signed with a personal certificate"; exit 1; }
    (cd "$OUT" && rm -f "Widefield-$VERSION.zip" && ditto -c -k --keepParent Widefield.app "Widefield-$VERSION.zip" && shasum -a 256 "Widefield-$VERSION.zip")
fi
echo "Built $APP $VERSION"
