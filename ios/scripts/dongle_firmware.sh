#!/usr/bin/env bash
# Builds the dongle's firmware and puts it in the app, which offers it to dongles that run an older
# version (dongle/lib/firmware_update/firmware_version.h). Run it before xcodegen, so the project
# includes it. The copy is git-ignored; an app built without it offers no update.
# Needs uv (https://docs.astral.sh/uv/).
set -euo pipefail

cd "$(dirname "$0")/../.."
OUT=ios/Phrasedeck/DongleFirmware.bin
rm -f "$OUT"
(cd dongle && uvx --python 3.13 --from platformio==6.2.0 pio run -e dongle)
IMAGE=dongle/.pio/build/dongle/firmware.bin
VERSION="$(sed -n 's/^#define PHRASEDECK_DONGLE_FIRMWARE \([0-9][0-9]*\)$/\1/p' dongle/lib/firmware_update/firmware_version.h)"
[ -n "$VERSION" ] || { echo "no version in firmware_version.h" >&2; exit 1; }
# The app reads the version from this text; without it the update would never be offered.
grep -aq "phrasedeck-dongle-firmware=$VERSION;" "$IMAGE" || { echo "the image doesn't name version $VERSION" >&2; exit 1; }
cp "$IMAGE" "$OUT"
echo "Dongle firmware $VERSION is in the app ($(wc -c < "$OUT" | tr -d ' ') bytes)."
