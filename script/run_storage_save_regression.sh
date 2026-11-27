#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$root/.build/VerificationDerivedData/Build"
products="$build/Products/Debug"
arch="$(uname -m)"
objects="$build/Intermediates.noindex/ZoneBox.build/Debug/ZoneBox.build/Objects-normal/$arch/ZoneBox.LinkFileList"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/zonebox-storage.XXXXXX")"
trap 'chmod -R u+w "$fixture"; rm -rf "$fixture"' EXIT

# Exercise the compiled app controllers with a test entry point and isolated support files.
awk '!/\/AppDelegate\.o$/' "$objects" > "$fixture/objects"
swiftc -parse-as-library -target "$arch-apple-macos14.0" -I "$products" -L "$products" \
    -lZoneBoxCore -Xlinker -filelist -Xlinker "$fixture/objects" \
    "$root/script/storage_save_regression.swift" -o "$fixture/check"
mkdir "$fixture/profile"
CFFIXED_USER_HOME="$fixture/profile" ZONEBOX_DISABLE_ANALYTICS=1 "$fixture/check" "$fixture/profile"
