#!/bin/zsh
# Copyright 2026 Peter Marelas
# SPDX-License-Identifier: Apache-2.0
# Builds the program for a release: out/dory2-metal-VERSION-macos-arm64.zip
# With DORY2_SIGN_IDENTITY it is signed with that Developer ID, and with DORY2_NOTARY_PROFILE (a keychain profile of notarytool) also notarized by Apple.
set -euo pipefail
cd "${0:A:h}/.."
version=$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/DoryServer/Server.swift)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
swift build -c release --arch arm64 --product dory --scratch-path "$work/build" -Xswiftc -gnone -Xswiftc -file-prefix-map -Xswiftc "$PWD=."
folder="$work/dory2-metal-$version"; mkdir -p "$folder" out
cp "$(swift build -c release --arch arm64 --product dory --scratch-path "$work/build" --show-bin-path)/dory" LICENSE NOTICE "$folder/"
strip -x "$folder/dory"
codesign --force --sign "${DORY2_SIGN_IDENTITY:--}" --identifier io.github.maralski.dory2-metal --options runtime ${DORY2_SIGN_IDENTITY:+--timestamp} "$folder/dory"
zip="$PWD/out/dory2-metal-$version-macos-arm64.zip"; rm -f "$zip"; ditto -c -k --norsrc --keepParent "$folder" "$zip"
if [[ -n "${DORY2_NOTARY_PROFILE:-}" ]]; then xcrun notarytool submit "$zip" --keychain-profile "$DORY2_NOTARY_PROFILE" --wait; fi
[[ $("$folder/dory" --version) == "dory2-metal $version" ]]
codesign --verify --strict "$folder/dory"
# what the README promises: it needs nothing but Apple's own libraries, and macOS 14
[[ -z $(otool -L "$folder/dory" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib|/System/Library)/') ]]
[[ $(vtool -show-build "$folder/dory") == *"minos 14.0"* ]]
shasum -a 256 "$zip"
