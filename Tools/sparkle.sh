#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache/updater
cd .cache/updater
archive=Sparkle-2.11.0.tar.xz
if [[ ! -f $archive ]]; then
    curl -fSL --retry 3 "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/$archive" -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
fi
echo "34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e  $archive" | shasum -a 256 -c -
rm -rf Sparkle.framework bin LICENSE
tar xf "$archive" Sparkle.framework bin LICENSE
codesign --verify --deep --strict Sparkle.framework
clang -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -F. -framework Sparkle -framework AppKit -Wl,-rpath,@executable_path/../Frameworks -Wl,-sectcreate,__TEXT,__info_plist,../../Updater/Info.plist ../../Updater/main.m -o CeramicUpdater
