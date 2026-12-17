#!/bin/sh
# Checks Vendor/WebRTC.xcframework. Set SKIP_HASH=1 to skip the comparison
# with the reference build's SHA-256 values (a framework you build yourself
# will usually differ). See Vendor/README.md.
set -eu

vendor_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
device="$vendor_dir/WebRTC.xcframework/ios-arm64/WebRTC.framework/WebRTC"
simulator="$vendor_dir/WebRTC.xcframework/ios-arm64-simulator/WebRTC.framework/WebRTC"

check_sha() {
  file=$1
  expected=$2
  test -s "$file" || {
    echo "missing WebRTC slice: $file (see Vendor/README.md)" >&2
    exit 1
  }
  if [ "${SKIP_HASH:-0}" = 1 ]; then
    return 0
  fi
  actual=$(shasum -a 256 "$file" | awk '{print $1}')
  test "$actual" = "$expected" || {
    echo "WebRTC hash mismatch: $file" >&2
    echo "(expected for the reference build; use SKIP_HASH=1 for your own build)" >&2
    exit 1
  }
}

check_sha "$device" e5b47864fe95f3b08590f89b80c061705e64156e62e0f23b0a56423feb3d8fdc
check_sha "$simulator" 9ce81d8178be8c7e0716811eeb80c4ea93d661935c32bcc4076277538fca965f
test -s "$vendor_dir/WebRTC.xcframework/LICENSE.md"
plutil -lint "$vendor_dir/WebRTC.xcframework/Info.plist" >/dev/null

echo "vendored WebRTC slices and manifest verified"
