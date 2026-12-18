#!/usr/bin/env bash
# Fails when the dongle's firmware changed since the newest release and its version didn't go up:
# dongles that run that release would never be offered the change.
# Needs the release tags (a full clone). Run it anywhere in the repository.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
HEADER=dongle/lib/firmware_update/firmware_version.h
# What goes into the image: its own code and the panel's libraries it uses.
SOURCES=(dongle/src dongle/lib dongle/platformio.ini firmware/lib/bt_pairing firmware/lib/hid_keys firmware/lib/send)

version() { sed -n 's/^#define PHRASEDECK_DONGLE_FIRMWARE \([0-9][0-9]*\)$/\1/p'; }

# The newest by number, on any branch: releases may be tagged on a release/ branch.
TAG="$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | sed -n 1p)"
[ -n "$TAG" ] || { echo "No release yet."; exit 0; }
if ! git cat-file -e "$TAG:$HEADER" 2>/dev/null; then
  echo "$TAG had no firmware version."
  exit 0
fi
OLD="$(git show "$TAG:$HEADER" | version)"
NEW="$(git show "HEAD:$HEADER" | version)"
[ -n "$OLD" ] && [ -n "$NEW" ] || { echo "Couldn't read the version in $HEADER." >&2; exit 1; }

if git diff --quiet "$TAG" HEAD -- "${SOURCES[@]}"; then
  echo "The firmware is the same as in $TAG (version $OLD)."
elif [ "$NEW" -gt "$OLD" ]; then
  echo "The firmware changed since $TAG, and its version went from $OLD to $NEW."
else
  echo "The dongle's firmware changed since $TAG, which has version $OLD. Set $((OLD + 1)) in $HEADER:" >&2
  git diff --stat "$TAG" HEAD -- "${SOURCES[@]}" >&2
  exit 1
fi
