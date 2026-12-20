#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

ARCH="${ARCH:-$(uname -m)}"
TARGET="${TARGET:-${ARCH}-apple-macosx14.2}"
BUNDLE_ID="io.github.ddayfg.audiorouter"

mkdir -p build/AudioRouter.app/Contents/MacOS

xcrun clang -target "$TARGET" -O2 -fblocks -std=c11 -c Sources/audioCore.c -o build/audioCore.o
xcrun swiftc -swift-version 6 -O -target "$TARGET" \
  -import-objc-header Sources/audioCore.h \
  Sources/audioRouter.swift build/audioCore.o \
  -framework AppKit -framework CoreAudio -framework AudioToolbox \
  -o build/AudioRouter.app/Contents/MacOS/AudioRouter

cp Info.plist build/AudioRouter.app/Contents/Info.plist
codesign --force --sign - --identifier "$BUNDLE_ID" build/AudioRouter.app
printf 'Built %s/build/AudioRouter.app (%s)\n' "$PWD" "$TARGET"
